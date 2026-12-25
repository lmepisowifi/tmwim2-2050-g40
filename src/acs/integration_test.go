// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"tr069acs/internal/cpesim"
	"tr069acs/internal/cwmp"
)

type harness struct {
	t       *testing.T
	dir     string
	st      *Store
	eng     *Engine
	cwmpSrv *httptest.Server
	apiSrv  *httptest.Server
	stop    chan struct{}
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	dir := t.TempDir()
	cfg := &Config{
		CWMPListen: ":7547", DataDir: dir, AuthMode: "digest", CPEUser: "acs", CPEPass: "cpepw",
		Token: "tok", CRUser: "cr", CRPass: "crpw", XMLLogMax: 1000, SessionTimeout: 30 * time.Second,
	}
	st, err := OpenStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	xl := NewXMLLog(1000, "")
	eng := NewEngine(cfg, st, cwmp.NewAuthenticator("tr069-acs", cfg.CPEUser, cfg.CPEPass, cfg.AuthMode), xl)
	api := &API{cfg: cfg, st: st, eng: eng, xl: xl}
	h := &harness{t: t, dir: dir, st: st, eng: eng, stop: make(chan struct{})}
	h.cwmpSrv = httptest.NewServer(eng)
	h.apiSrv = httptest.NewServer(api)
	go eng.RunJanitor(h.stop)
	t.Cleanup(func() { close(h.stop); h.cwmpSrv.Close(); h.apiSrv.Close() })
	return h
}

func (h *harness) sim(serial string, mod func(*cpesim.Config)) *cpesim.Sim {
	h.t.Helper()
	c := cpesim.Config{ACSURL: h.cwmpSrv.URL + "/acs", ACSUser: "acs", ACSPass: "cpepw", CRUser: "cr", CRPass: "crpw", Serial: serial}
	if mod != nil {
		mod(&c)
	}
	s := cpesim.New(c)
	if err := s.Start(); err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(s.Close)
	return s
}

// call performs an authenticated API request; out may be nil.
func (h *harness) call(method, path string, body any, out any) int {
	h.t.Helper()
	var rd *bytes.Reader
	if body != nil {
		raw, _ := json.Marshal(body)
		rd = bytes.NewReader(raw)
	} else {
		rd = bytes.NewReader(nil)
	}
	req, _ := http.NewRequest(method, h.apiSrv.URL+"/api/"+path, rd)
	req.Header.Set("X-Token", "tok")
	if method != http.MethodGet {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		h.t.Fatal(err)
	}
	defer resp.Body.Close()
	if out != nil {
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			h.t.Fatalf("%s %s: decode: %v", method, path, err)
		}
	}
	return resp.StatusCode
}

type taskInfo struct {
	ID      int64  `json:"id"`
	Title   string `json:"title"`
	State   string `json:"state"`
	Error   string `json:"error"`
	Results []struct {
		Kind, Status, Detail string
	} `json:"results"`
}

func (h *harness) tasks(dev string) []taskInfo {
	var ts []taskInfo
	h.call("GET", "devices/"+dev+"/tasks", nil, &ts)
	return ts
}

// waitTask waits until the given task reaches a final state.
func (h *harness) waitTask(dev string, id int64) taskInfo {
	h.t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		for _, tk := range h.tasks(dev) {
			if tk.ID == id && (tk.State == "done" || tk.State == "failed" || tk.State == "cancelled") {
				return tk
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	h.t.Fatalf("task %d on %s did not finish; tasks: %+v", id, dev, h.tasks(dev))
	return taskInfo{}
}

// do queues an action and waits for its task.
func (h *harness) do(dev, path string, body any) (taskInfo, map[string]any) {
	h.t.Helper()
	var resp map[string]any
	if code := h.call("POST", "devices/"+dev+"/"+path, body, &resp); code != 200 {
		h.t.Fatalf("POST %s -> %d %v", path, code, resp)
	}
	tk, _ := resp["task"].(map[string]any)
	id := int64(tk["id"].(float64))
	return h.waitTask(dev, id), resp
}

func (h *harness) mustDo(dev, path string, body any) taskInfo {
	h.t.Helper()
	tk, _ := h.do(dev, path, body)
	if tk.State != "done" {
		h.t.Fatalf("%s: task %q ended %s: %s %+v", path, tk.Title, tk.State, tk.Error, tk.Results)
	}
	return tk
}

func (h *harness) waitDiscovered(dev string) {
	h.t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		var d deviceSummary
		if h.call("GET", "devices/"+dev, nil, &d) == 200 && d.Discovered && d.Pending == 0 && d.Running == 0 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	h.t.Fatalf("device %s was not discovered in time; tasks: %+v", dev, h.tasks(dev))
}

type viewResp struct {
	Supported bool
	Instances []struct {
		Path     string
		Kind     string
		Security *Security
		Fields   []ViewField
		Extra    []ViewField
	}
}

func (h *harness) view(dev, g string) viewResp {
	var v viewResp
	h.call("GET", "devices/"+dev+"/view/"+g, nil, &v)
	return v
}

func (v viewResp) field(path, key string) (ViewField, bool) {
	for _, i := range v.Instances {
		if i.Path == path {
			for _, f := range append(append([]ViewField{}, i.Fields...), i.Extra...) {
				if f.Key == key {
					return f, true
				}
			}
		}
	}
	return ViewField{}, false
}

const (
	R098 = "InternetGatewayDevice."
	wl1  = "InternetGatewayDevice.LANDevice.1.WLANConfiguration.1."
	wan1 = "InternetGatewayDevice.WANDevice.1.WANConnectionDevice."
)

func TestEndToEnd(t *testing.T) {
	h := newHarness(t)
	sim := h.sim("SIM000001", nil)
	dev := sim.DeviceSlug()

	t.Run("authentication", func(t *testing.T) {
		resp, err := http.Post(h.cwmpSrv.URL+"/acs", "text/xml", strings.NewReader("<x/>"))
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != 401 || !strings.Contains(strings.Join(resp.Header.Values("WWW-Authenticate"), ";"), "Digest") {
			t.Fatalf("CPE without credentials: got %d %v", resp.StatusCode, resp.Header)
		}
		// wrong password must not get in
		bad := &cwmp.ClientAuth{User: "acs", Pass: "nope"}
		r2, err := bad.Do(http.DefaultClient, "POST", h.cwmpSrv.URL+"/acs", []byte("<x/>"), nil)
		if err != nil {
			t.Fatal(err)
		}
		r2.Body.Close()
		if r2.StatusCode != 401 {
			t.Fatalf("wrong CPE password accepted: %d", r2.StatusCode)
		}
		r3, _ := http.Get(h.apiSrv.URL + "/api/devices")
		r3.Body.Close()
		if r3.StatusCode != 403 {
			t.Fatalf("API reachable without the token: %d", r3.StatusCode)
		}
		req, _ := http.NewRequest("POST", h.apiSrv.URL+"/api/devices/x/reboot", strings.NewReader("a=b"))
		req.Header.Set("X-Token", "tok")
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r4, _ := http.DefaultClient.Do(req)
		r4.Body.Close()
		if r4.StatusCode != 415 {
			t.Fatalf("form POST not rejected (CSRF guard): %d", r4.StatusCode)
		}
	})

	t.Run("bootstrap and discovery", func(t *testing.T) {
		if err := sim.Session(); err != nil {
			t.Fatal(err)
		}
		h.waitDiscovered(dev)
		var d deviceSummary
		h.call("GET", "devices/"+dev, nil, &d)
		if d.Manufacturer != "Example" || d.Root != "InternetGatewayDevice." || d.ConnReqURL != sim.CRURL() {
			t.Fatalf("bad device record: %+v", d)
		}
		if d.ParamCount < sim.ParamCount() {
			t.Fatalf("discovered %d names, device has %d leaves", d.ParamCount, sim.ParamCount())
		}
		ts := h.tasks(dev)
		if len(ts) != 1 || ts[0].State != "done" {
			t.Fatalf("expected one finished discovery task, got %+v", ts)
		}
		last := ts[0].Results[len(ts[0].Results)-1]
		if !strings.Contains(last.Detail, "2 unreadable skipped") {
			t.Fatalf("bisecting bulk read should skip exactly the 2 unreadable parameters: %+v", ts[0].Results)
		}
	})

	t.Run("views", func(t *testing.T) {
		w := h.view(dev, "wifi")
		if len(w.Instances) != 2 {
			t.Fatalf("wifi view: %+v", w)
		}
		if f, ok := w.field(wl1, "SSID"); !ok || f.Value != "SimNet-2G" || !f.Writable {
			t.Fatalf("SSID field: %+v ok=%v", f, ok)
		}
		if f, ok := w.field(wl1, "PreSharedKey.1.KeyPassphrase"); !ok || !f.Secret {
			t.Fatalf("password field missing or not secret: %+v", f)
		}
		if f, ok := w.field(wl1, "BSSID"); !ok || f.Writable {
			t.Fatalf("BSSID must be read-only: %+v", f)
		}
		if e := h.view(dev, "ethernet"); len(e.Instances) != 4 {
			t.Fatalf("ethernet view: %+v", e)
		}
		ip := h.view(dev, "wan")
		if len(ip.Instances) != 1 {
			t.Fatalf("wanip view: %+v", ip)
		}
		if f, ok := ip.field(wan1+"1.WANIPConnection.1.", "X_CT-COM_VLANMode"); !ok || !f.Writable {
			t.Fatalf("vendor VLAN leaf should appear as an editable extra: %+v ok=%v", f, ok)
		}
	})

	t.Run("change SSID with connection request", func(t *testing.T) {
		tk, resp := h.do(dev, "set", map[string]any{"params": map[string]string{wl1 + "SSID": "Renamed", wl1 + "Enable": "false"}, "connect": true})
		if resp["connect"] != "sent" {
			t.Fatalf("connection request: %v", resp["connect"])
		}
		if tk.State != "done" {
			t.Fatalf("task: %+v", tk)
		}
		if v, _ := sim.Get(wl1 + "SSID"); v != "Renamed" {
			t.Fatalf("device SSID = %q", v)
		}
		if v, _ := sim.Get(wl1 + "Enable"); v != "0" {
			t.Fatalf("boolean should be sent as 0, device has %q", v)
		}
		if f, _ := h.view(dev, "wifi").field(wl1, "SSID"); f.Value != "Renamed" {
			t.Fatalf("ACS view not refreshed: %+v", f)
		}
	})

	t.Run("device faults are reported and nothing is half applied", func(t *testing.T) {
		tk, _ := h.do(dev, "set", map[string]any{"params": map[string]string{wl1 + "Channel": "999", wl1 + "SSID": "ShouldNotStick"}, "connect": true})
		if tk.State != "failed" || !strings.Contains(tk.Error, "9007") {
			t.Fatalf("expected failed task with fault 9007, got %+v", tk)
		}
		if v, _ := sim.Get(wl1 + "SSID"); v != "Renamed" {
			t.Fatalf("set was not atomic: SSID = %q", v)
		}
		var e map[string]string
		if code := h.call("POST", "devices/"+dev+"/set", map[string]any{"params": map[string]string{wl1 + "BSSID": "x"}}, &e); code != 400 {
			t.Fatalf("read-only parameter should be rejected up front, got %d %v", code, e)
		}
	})

	t.Run("wifi security preset", func(t *testing.T) {
		var e map[string]string
		if code := h.call("POST", "devices/"+dev+"/wifi/security", map[string]any{"path": wl1, "mode": "wpa2", "password": "short"}, &e); code != 400 {
			t.Fatalf("short passphrase accepted: %d", code)
		}
		h.mustDo(dev, "wifi/security", map[string]any{"path": wl1, "mode": "wpa2", "password": "correct horse 1", "connect": true})
		for leaf, want := range map[string]string{"BeaconType": "11i", "IEEE11iEncryptionModes": "AESEncryption", "PreSharedKey.1.KeyPassphrase": "correct horse 1", "KeyPassphrase": "correct horse 1"} {
			if v, _ := sim.Get(wl1 + leaf); v != want {
				t.Fatalf("%s = %q, want %q", leaf, v, want)
			}
		}
		// the device reads passwords back empty; the ACS must keep what it set
		if f, _ := h.view(dev, "wifi").field(wl1, "PreSharedKey.1.KeyPassphrase"); f.Value != "correct horse 1" {
			t.Fatalf("stored password lost: %+v", f)
		}
	})

	t.Run("create WAN profiles", func(t *testing.T) {
		tk := h.mustDo(dev, "wan/create", map[string]any{
			"type": "dhcp", "name": "iptv", "connDevice": "new", "nat": false,
			"extra":   []map[string]string{{"leaf": "X_CT-COM_VLANMode", "value": "1"}, {"leaf": "X_CT-COM_VLANIDMark", "value": "100", "type": "uint"}},
			"connect": true,
		})
		if len(tk.Results) < 5 {
			t.Fatalf("expected add, add, set, getnames, getprefix results: %+v", tk.Results)
		}
		base := wan1 + "2.WANIPConnection.1."
		for leaf, want := range map[string]string{"Name": "iptv", "AddressingType": "DHCP", "NATEnabled": "0", "X_CT-COM_VLANMode": "1", "X_CT-COM_VLANIDMark": "100", "Enable": "1"} {
			if v, ok := sim.Get(base + leaf); !ok || v != want {
				t.Fatalf("%s = %q (present=%v), want %q", leaf, v, ok, want)
			}
		}
		if ip := h.view(dev, "wan"); len(ip.Instances) != 2 {
			t.Fatalf("ACS should now show 2 IP connections: %+v", ip)
		} else if f, _ := ip.field(base, "Name"); f.Value != "iptv" {
			t.Fatalf("new instance not read back: %+v", f)
		}

		h.mustDo(dev, "wan/create", map[string]any{"type": "pppoe", "name": "isp", "connDevice": "1", "username": "user@isp", "password": "pppsecret", "service": "isp1", "connect": true})
		ppp := wan1 + "1.WANPPPConnection.1."
		if v, _ := sim.Get(ppp + "Username"); v != "user@isp" {
			t.Fatalf("PPPoE username = %q", v)
		}
		if v, _ := sim.Get(ppp + "Password"); v != "pppsecret" {
			t.Fatalf("PPPoE password not set")
		}
		var e map[string]string
		if code := h.call("POST", "devices/"+dev+"/wan/create", map[string]any{"type": "static", "name": "x", "ip": "10.0.0.2"}, &e); code != 400 {
			t.Fatalf("static profile without mask/gateway accepted: %d", code)
		}
	})

	t.Run("delete WAN profile", func(t *testing.T) {
		h.mustDo(dev, "wan/delete", map[string]any{"path": wan1 + "2.WANIPConnection.1.", "connect": true})
		if sim.HasObject(wan1 + "2.WANIPConnection.1.") {
			t.Fatal("instance still on the device")
		}
		if ip := h.view(dev, "wan"); len(ip.Instances) != 2 {
			t.Fatalf("ACS still lists the deleted connection: %+v", ip)
		}
	})

	t.Run("provision connection-request login", func(t *testing.T) {
		h.mustDo(dev, "provision", map[string]any{"crUser": "newcr", "crPass": "newcrpw", "interval": 600, "connect": true})
		ms := "InternetGatewayDevice.ManagementServer."
		if v, _ := sim.Get(ms + "ConnectionRequestUsername"); v != "newcr" {
			t.Fatalf("CR username = %q", v)
		}
		if v, _ := sim.Get(ms + "PeriodicInformInterval"); v != "600" {
			t.Fatalf("interval = %q", v)
		}
	})

	t.Run("provisioned login is adopted by the ACS", func(t *testing.T) {
		var d deviceSummary
		h.call("GET", "devices/"+dev, nil, &d)
		if d.CRUser != "newcr" || !d.CRPassSet {
			t.Fatalf("ACS did not adopt the new connection-request login: %+v", d)
		}
	})

	t.Run("reboot", func(t *testing.T) {
		before := sim.Boots()
		h.mustDo(dev, "reboot", map[string]any{"connect": true})
		deadline := time.Now().Add(10 * time.Second)
		for sim.Boots() == before && time.Now().Before(deadline) {
			time.Sleep(50 * time.Millisecond)
		}
		if sim.Boots() != before+1 {
			t.Fatalf("device did not reboot (boots %d -> %d)", before, sim.Boots())
		}
		deadline = time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			var d deviceSummary
			h.call("GET", "devices/"+dev, nil, &d)
			if contains(d.Events, "1 BOOT") {
				return
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatal("ACS never saw the post-reboot Inform")
	})

	t.Run("raw XML log", func(t *testing.T) {
		var l []LogEntry
		h.call("GET", "log?device="+dev+"&limit=500", nil, &l)
		if len(l) < 10 {
			t.Fatalf("only %d log entries", len(l))
		}
		seen := false
		for _, e := range l {
			seen = seen || (e.Dir == "ACS->CPE" && strings.Contains(e.Body, "InformResponse"))
		}
		if !seen {
			t.Fatal("no InformResponse in the XML log")
		}
	})

	t.Run("cookie-less CPE (session found by address)", func(t *testing.T) {
		s2 := h.sim("SIM000002", func(c *cpesim.Config) { c.NoCookies = true })
		if err := s2.Session(); err != nil {
			t.Fatal(err)
		}
		h.waitDiscovered(s2.DeviceSlug())
	})

	t.Run("CPE that refuses the whole-tree request (level-by-level crawl)", func(t *testing.T) {
		s3 := h.sim("SIM000003", func(c *cpesim.Config) { c.RefuseFullTree = true })
		if err := s3.Session(); err != nil {
			t.Fatal(err)
		}
		h.waitDiscovered(s3.DeviceSlug())
		var d deviceSummary
		h.call("GET", "devices/"+s3.DeviceSlug(), nil, &d)
		if d.ParamCount < s3.ParamCount() {
			t.Fatalf("crawl found %d names, device has %d leaves", d.ParamCount, s3.ParamCount())
		}
		if f, ok := h.view(s3.DeviceSlug(), "wifi").field(wl1, "SSID"); !ok || f.Value != "SimNet-2G" {
			t.Fatalf("values missing after crawl: %+v", f)
		}
	})

	t.Run("state survives a restart", func(t *testing.T) {
		h.st.Flush()
		st2, err := OpenStore(h.dir)
		if err != nil {
			t.Fatal(err)
		}
		var params, tasks int
		var pass, user string
		if !st2.View(dev, func(d *Device) {
			params, tasks, user = len(d.Params), len(d.Tasks), d.CRUser
			pass = val(d, wl1+"PreSharedKey.1.KeyPassphrase")
		}) {
			t.Fatal("device missing after reload")
		}
		if params > 12 || tasks != 0 || pass != "correct horse 1" || user != "newcr" {
			t.Fatalf("only the login and the passwords belong in the flash: params=%d tasks=%d pass=%q user=%q", params, tasks, pass, user)
		}
	})

	t.Run("a report that changes nothing writes nothing", func(t *testing.T) {
		f := h.st.path(dev)
		h.st.Flush()
		_ = os.Chtimes(f, time.Unix(1, 0), time.Unix(1, 0))
		if err := sim.Session(); err != nil {
			t.Fatal(err)
		}
		h.waitDiscovered(dev)
		h.st.Flush()
		if i, err := os.Stat(f); err != nil || i.ModTime().Unix() != 1 {
			t.Fatalf("written again: %v %v", i, err)
		}
	})
}

// A CPE that sends Inform and then never answers the ACS's RPCs must not be
// able to keep the server looping, and its task must be retried later.
func TestUnresponsiveCPE(t *testing.T) {
	h := newHarness(t)
	did := cwmp.DeviceID{Manufacturer: "Bad", OUI: "AAAAAA", ProductClass: "Mute", SerialNumber: "1"}
	hc := &http.Client{}
	ca := &cwmp.ClientAuth{User: "acs", Pass: "cpepw"}
	post := func(b []byte) (int, string, int) {
		resp, err := ca.Do(hc, "POST", h.cwmpSrv.URL+"/acs", b, map[string]string{"Content-Type": "text/xml"})
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var buf bytes.Buffer
		_, _ = buf.ReadFrom(resp.Body)
		return resp.StatusCode, buf.String(), len(resp.Header.Values("Content-Length"))
	}
	hc.Jar, _ = cookiejar.New(nil)
	code, body, cl := post(cwmp.BuildEnvelope(cwmp.DefaultNS, "i1", cwmp.InformBody(did, []string{"0 BOOTSTRAP"}, nil, 0)))
	if code != 200 || !strings.Contains(body, "InformResponse") || cl != 1 {
		t.Fatalf("Inform: %d content-length headers=%d %q", code, cl, body)
	}
	got204 := false
	for i := 0; i < 6; i++ {
		code, body, _ = post(nil) // never answers anything
		if code == 204 {
			got204 = true
			break
		}
		if !strings.Contains(body, "GetParameterNames") {
			t.Fatalf("unexpected reply %d %q", code, body)
		}
	}
	if !got204 {
		t.Fatal("server kept repeating the request to a CPE that never answers")
	}
	ts := h.tasks("AAAAAA-Mute-1")
	if len(ts) != 1 || ts[0].State != "pending" {
		t.Fatalf("discovery should be re-queued for the next session, got %+v", ts)
	}
}

// role gives a field of the n-th entry by its role: this is all that the page uses
func (v viewResp) role(n int, role string) ViewField {
	if n < len(v.Instances) {
		for _, f := range v.Instances[n].Fields {
			if f.Role == role {
				return f
			}
		}
	}
	return ViewField{Value: "(none)"}
}

// The same steps with the newer data model and with both ways to have a VLAN: what the page does is the same for all devices
func TestEveryModel(t *testing.T) {
	for name, mod := range map[string]func(*cpesim.Config){
		"tr098":          func(c *cpesim.Config) {},
		"tr098-vlan-dev": func(c *cpesim.Config) { c.VLANBelowDevice = true },
		"tr181":          func(c *cpesim.Config) { c.Model181 = true },
		"tr181-crawl":    func(c *cpesim.Config) { c.Model181, c.RefuseFullTree = true, true },
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			sim := h.sim("S1", mod)
			dev := sim.DeviceSlug()
			if err := sim.Session(); err != nil {
				t.Fatal(err)
			}
			h.waitDiscovered(dev)
			get := func(f ViewField) string { v, _ := sim.Get(f.Name); return v }
			ck := func(what, got, want string) {
				t.Helper()
				if got != want {
					t.Fatalf("%s: got %q, want %q", what, got, want)
				}
			}
			w := h.view(dev, "wifi")
			ck("two WiFis", fmt.Sprint(len(w.Instances)), "2")
			set := map[string]string{w.role(1, "ssid").Name: "Piso WiFi", w.role(1, "channel").Name: "44", w.role(1, "visible").Name: "0"}
			h.mustDo(dev, "set", map[string]any{"params": set, "connect": true})
			ck("name", get(w.role(1, "ssid")), "Piso WiFi")
			ck("channel", get(w.role(1, "channel")), "44")
			ck("the other WiFi keeps its name", get(w.role(0, "ssid")), w.role(0, "ssid").Value)
			s := w.Instances[1].Security
			ck("security", s.Mode, "wpa2")
			h.mustDo(dev, "wifi/security", map[string]any{"path": s.Path, "mode": "open", "connect": true})
			ck("open", h.view(dev, "wifi").Instances[1].Security.Mode, "open")
			h.mustDo(dev, "wifi/security", map[string]any{"path": s.Path, "mode": "wpa2", "password": "p&ss <word>", "connect": true})
			ck("password", get(w.role(1, "password")), "p&ss <word>")
			ck("closed", h.view(dev, "wifi").Instances[1].Security.Mode, "wpa2")
			ck("and the first one was not touched", h.view(dev, "wifi").role(0, "password").Value, "")

			e := h.view(dev, "ethernet")
			h.mustDo(dev, "set", map[string]any{"params": map[string]string{e.role(1, "speed").Name: "100", e.role(1, "enabled").Name: "0"}, "connect": true})
			ck("port speed", get(e.role(1, "speed")), "100")
			ck("port off", get(e.role(1, "enabled")), "0")

			// WAN: one is there. The kinds, a VLAN, and away again
			wan := h.view(dev, "wan")
			ck("one WAN profile", fmt.Sprint(len(wan.Instances)), "1")
			ck("its kind", wan.Instances[0].Kind, "dhcp")
			ck("its name", wan.role(0, "name").Value, "internet")
			names := sim.Names()
			for _, r := range []map[string]any{
				{"type": "pppoe", "name": "isp", "username": "u${ip}", "password": "p${x}", "vlan": 100},
				{"type": "static", "name": "fix", "ip": "198.51.100.2", "mask": "255.255.255.0", "gateway": "198.51.100.1", "vlan": 0},
				{"type": "dhcp", "name": "iptv", "vlan": 200, "nat": false},
			} {
				r["connect"] = true
				h.mustDo(dev, "wan/create", r)
				v := h.view(dev, "wan")
				ck("a second profile", fmt.Sprint(len(v.Instances)), "2")
				n := 0
				for i := range v.Instances {
					if v.role(i, "name").Value == r["name"] {
						n = i
					}
				}
				ck("kind", v.Instances[n].Kind, r["type"].(string))
				ck("on", get(v.role(n, "enabled")), "1")
				if x := r["vlan"].(int); x > 0 {
					ck("VLAN", get(v.role(n, "vlan")), fmt.Sprint(x))
				}
				switch r["type"] {
				case "pppoe":
					ck("user, not touched", get(v.role(n, "username")), "u${ip}")
					ck("password", get(v.role(n, "password")), "p${x}")
				case "static":
					ck("ip", get(v.role(n, "ip")), "198.51.100.2")
					ck("gateway", get(v.role(n, "gateway")), "198.51.100.1")
				}
				h.mustDo(dev, "wan/delete", map[string]any{"path": v.Instances[n].Path, "connect": true})
				ck("deleted", fmt.Sprint(len(h.view(dev, "wan").Instances)), "1")
			}
			if after := sim.Names(); after != names && !strings.HasPrefix(name, "tr098") { // (TR-098 keeps the empty WANConnectionDevice)
				t.Fatalf("something of a deleted profile is left: %d names before, %d after", names, after)
			}
			ck("the first profile still works", get(wan.role(0, "enabled")), "1")
		})
	}
}

func TestVLANSwitch(t *testing.T) {
	d := &Device{Root: R098, Params: map[string]*Param{}}
	c := wan1 + "1.WANIPConnection.1."
	for n, p := range map[string]*Param{"X_RTK_VlanMuxID": {V: "-1", T: "xsd:int", W: 1}, "X_RTK_VlanEnable": {V: "0", T: "xsd:boolean", W: 1}, "X_RTK_VlanMux8021p": {V: "0", T: "xsd:int", W: 1}, "Enable": {V: "1", T: "xsd:boolean", W: 1}} {
		d.Params[c+n] = p
	}
	id, mode := vlanOf(d, c)
	if id != c+"X_RTK_VlanMuxID" || mode != c+"X_RTK_VlanEnable" {
		t.Fatalf("%q %q", id, mode)
	}
	if v, typ := vlanOn(d, mode); v != "1" || typ != "xsd:boolean" {
		t.Fatalf("%q %q", v, typ)
	}
}

// When a profile cannot be made completely, nothing of it stays on the device
func TestUnfinishedProfile(t *testing.T) {
	h := newHarness(t)
	sim := h.sim("S2", func(c *cpesim.Config) { c.Model181, c.RefuseAdd = true, "NAT.InterfaceSetting." })
	dev := sim.DeviceSlug()
	_ = sim.Session()
	h.waitDiscovered(dev)
	names := sim.Names()
	tk, _ := h.do(dev, "wan/create", map[string]any{"type": "pppoe", "name": "isp", "username": "u", "password": "p", "connect": true})
	if tk.State != "failed" {
		t.Fatalf("%+v", tk)
	}
	h.waitDiscovered(dev) // the clean-up runs in the same visit
	if n := sim.Names(); n != names {
		t.Fatalf("%d names before, %d after: %+v", names, n, h.tasks(dev))
	}
}

// A new device gets its own login and a short interval by itself; after a factory reset it gets them again
func TestFirstSetUp(t *testing.T) {
	h := newHarness(t)
	h.eng.cfg.Provision = true
	for _, m := range []bool{false, true} {
		sim := h.sim(fmt.Sprint("P", m), func(c *cpesim.Config) { c.Model181 = m })
		dev := sim.DeviceSlug()
		if err := sim.Session(); err != nil {
			t.Fatal(err)
		}
		h.waitDiscovered(dev)
		var d deviceSummary
		h.call("GET", "devices/"+dev, nil, &d)
		ms := d.Root + "ManagementServer."
		u, _ := sim.Get(ms + "ConnectionRequestUsername")
		i, _ := sim.Get(ms + "PeriodicInformInterval")
		if u != "acs" || i != "300" || d.CRUser != "acs" || !d.CRPassSet || len(h.tasks(dev)) != 2 {
			t.Fatalf("%q %q %+v %+v", u, i, d, h.tasks(dev))
		}
		h.mustDo(dev, "reboot", map[string]any{"connect": true}) // it can be called with that login
		h.do(dev, "factory-reset", map[string]any{"connect": true, "confirm": true})
		for n := 0; n < 200; n++ {
			if u, _ = sim.Get(ms + "ConnectionRequestUsername"); u == "acs" && sim.Boots() >= 2 {
				break
			}
			if n%40 == 39 { // a real device reports again by itself
				_ = sim.Session()
			}
			time.Sleep(50 * time.Millisecond)
		}
		if u != "acs" || sim.Boots() < 2 {
			t.Fatal("not set up again after the factory reset")
		}
	}
}

// Nobody without the password makes the server read much, and a device can't send the server's connection request to somebody else
func TestLimits(t *testing.T) {
	h := newHarness(t)
	resp, err := http.Post(h.cwmpSrv.URL+"/acs", "text/xml", strings.NewReader(strings.Repeat("x", 200<<10)))
	if err == nil {
		resp.Body.Close()
		if resp.StatusCode != 401 {
			t.Fatalf("%d", resp.StatusCode)
		}
	}
	ca := &cwmp.ClientAuth{User: "acs", Pass: "cpepw"}
	r2, err := ca.Do(http.DefaultClient, "POST", h.cwmpSrv.URL+"/acs", bytes.Repeat([]byte("x"), maxMessage+10), nil)
	if err != nil {
		t.Fatal(err)
	}
	r2.Body.Close()
	if r2.StatusCode != 413 {
		t.Fatalf("too big a message: %d", r2.StatusCode)
	}
	hit := ""
	victim := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hit = r.Host }))
	defer victim.Close()
	port := victim.URL[strings.LastIndex(victim.URL, ":")+1:]
	h.st.UpsertDevice("evil", func(d *Device, _ bool) { d.IP, d.ConnReqURL = "127.0.0.1", "http://192.0.2.1:"+port+"/x" })
	if err := h.eng.ConnectionRequest("evil"); err != nil || hit != "127.0.0.1:"+port {
		t.Fatalf("%v %q", err, hit)
	}
	for i := 0; i < maxDevices+5; i++ {
		h.st.UpsertDevice(fmt.Sprint("d", i), func(*Device, bool) {})
	}
	if n := len(h.st.IDs()); n != maxDevices {
		t.Fatalf("%d devices", n)
	}
}
