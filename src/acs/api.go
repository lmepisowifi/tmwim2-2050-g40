// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package main

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	"tr069acs/internal/cwmp"
)

// API serves the JSON API for acs.cgi. It listens on 127.0.0.1 only and wants the token that acs_ctl.sh made for this start: the login is the
// one of the web interface.
type API struct {
	cfg *Config
	st  *Store
	eng *Engine
	xl  *XMLLog
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, format string, args ...any) {
	writeJSON(w, code, map[string]string{"error": fmt.Sprintf(format, args...)})
}

func readJSON(r *http.Request, v any) error {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		return err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return nil
	}
	return json.Unmarshal(raw, v)
}

func (a *API) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/healthz" {
		fmt.Fprintln(w, "ok")
		return
	}
	if a.cfg.Token == "" || subtle.ConstantTimeCompare([]byte(r.Header.Get("X-Token")), []byte(a.cfg.Token)) != 1 {
		writeErr(w, http.StatusForbidden, "no access")
		return
	}
	if !strings.HasPrefix(r.URL.Path, "/api/") {
		http.NotFound(w, r)
		return
	}
	// A cross-site form cannot send application/json, so requiring it on
	// every state-changing call blocks CSRF against the browser-cached login.
	if r.Method != http.MethodGet && !strings.HasPrefix(r.Header.Get("Content-Type"), "application/json") {
		writeErr(w, http.StatusUnsupportedMediaType, "Content-Type must be application/json")
		return
	}
	parts := strings.Split(strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/"), "/"), "/")
	switch parts[0] {
	case "devices":
		if len(parts) == 1 && r.Method == http.MethodGet {
			a.listDevices(w)
			return
		}
		if len(parts) >= 2 {
			a.device(w, r, parts[1], parts[2:])
			return
		}
	case "log":
		if r.Method == http.MethodGet {
			limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
			if limit <= 0 || limit > 500 {
				limit = 100
			}
			writeJSON(w, 200, a.xl.List(r.URL.Query().Get("device"), limit))
			return
		}
	case "config":
		if r.Method == http.MethodGet {
			a.config(w, r)
			return
		}
	}
	writeErr(w, http.StatusNotFound, "no such endpoint")
}

func (a *API) config(w http.ResponseWriter, r *http.Request) {
	_, port, _ := net.SplitHostPort(a.cfg.CWMPListen)
	writeJSON(w, 200, map[string]any{"port": port, "cpeUser": a.cfg.CPEUser, "cpePass": a.cfg.CPEPass, "version": version})
}

type deviceSummary struct {
	ID              string   `json:"id"`
	Manufacturer    string   `json:"manufacturer"`
	OUI             string   `json:"oui"`
	ProductClass    string   `json:"productClass"`
	Serial          string   `json:"serial"`
	SoftwareVersion string   `json:"softwareVersion"`
	HardwareVersion string   `json:"hardwareVersion"`
	Root            string   `json:"root"`
	IP              string   `json:"ip"`
	ConnReqURL      string   `json:"connReqUrl"`
	CRUser          string   `json:"crUser"`
	CRPassSet       bool     `json:"crPassSet"`
	FirstSeen       int64    `json:"firstSeen"`
	Ago             int64    `json:"ago"` // seconds since the last report, -1 = none since the start
	MAC             string   `json:"mac"`
	Events          []string `json:"events"`
	Discovered      bool     `json:"discovered"`
	ParamCount      int      `json:"paramCount"`
	Pending         int      `json:"pending"`
	Running         int      `json:"running"`
}

// macOf looks up who has the address, for the name that the owner gave to the MAC
func macOf(ip string) string {
	raw, err := os.ReadFile("/proc/net/arp")
	if err != nil || ip == "" {
		return ""
	}
	for _, l := range strings.Split(string(raw), "\n") {
		if f := strings.Fields(l); len(f) > 3 && f[0] == ip && f[3] != "00:00:00:00:00:00" {
			return strings.ToLower(f[3])
		}
	}
	return ""
}

func summarize(d *Device) deviceSummary {
	s := deviceSummary{
		ID: d.ID, Manufacturer: d.Manufacturer, OUI: d.OUI, ProductClass: d.ProductClass, Serial: d.Serial,
		SoftwareVersion: d.SoftwareVersion, HardwareVersion: d.HardwareVersion, Root: d.Root, IP: d.IP,
		ConnReqURL: d.ConnReqURL, CRUser: d.CRUser, CRPassSet: d.CRPass != "", FirstSeen: d.FirstSeen,
		Ago: -1, MAC: macOf(d.IP), Events: d.LastEvents, Discovered: d.Discovered, ParamCount: len(d.Params),
	}
	if !d.seen.IsZero() {
		s.Ago = int64(time.Since(d.seen).Seconds())
	}
	for _, t := range d.Tasks {
		switch t.State {
		case "pending":
			s.Pending++
		case "running":
			s.Running++
		}
	}
	return s
}

func (a *API) listDevices(w http.ResponseWriter) {
	out := []deviceSummary{}
	for _, id := range a.st.IDs() {
		a.st.View(id, func(d *Device) { out = append(out, summarize(d)) })
	}
	sort.Slice(out, func(i, j int) bool { return naturalLess(out[i].ID, out[j].ID) })
	writeJSON(w, 200, out)
}

func maskTask(t *Task) *Task {
	c := *t
	c.Ops = make([]Op, len(t.Ops))
	for i, op := range t.Ops {
		o := op
		if op.Pass != "" {
			o.Pass = "••••"
		}
		o.Params = make([]cwmp.ParamValue, len(op.Params))
		for j, p := range op.Params {
			if isSecretName(p.Name) {
				p.Value = "••••"
			}
			o.Params[j] = p
		}
		c.Ops[i] = o
	}
	return &c
}

// queue stores a task and optionally pokes the device with a connection request.
func (a *API) queue(w http.ResponseWriter, id, title string, ops []Op, connect bool) {
	a.queueMod(w, id, title, ops, connect, nil)
}

func (a *API) queueMod(w http.ResponseWriter, id, title string, ops []Op, connect bool, mod func(*Task)) {
	t, err := a.st.AddTaskMod(id, title, ops, "", mod)
	if err != nil {
		writeErr(w, 404, "%v", err)
		return
	}
	resp := map[string]any{"task": maskTask(t)}
	if connect {
		if err := a.eng.ConnectionRequest(id); err != nil {
			resp["connect"] = "failed: " + err.Error()
		} else {
			resp["connect"] = "sent"
		}
	}
	writeJSON(w, 200, resp)
}

func (a *API) device(w http.ResponseWriter, r *http.Request, id string, rest []string) {
	if !a.st.View(id, func(*Device) {}) {
		writeErr(w, 404, "unknown device %q", id)
		return
	}
	act := ""
	if len(rest) > 0 {
		act = rest[0]
	}
	post := r.Method == http.MethodPost

	switch {
	case act == "" && r.Method == http.MethodGet:
		var s deviceSummary
		a.st.View(id, func(d *Device) { s = summarize(d) })
		writeJSON(w, 200, s)
	case act == "" && r.Method == http.MethodDelete:
		a.st.Delete(id)
		writeJSON(w, 200, map[string]bool{"ok": true})
	case act == "settings" && r.Method == http.MethodPut:
		var req struct {
			CRUser string  `json:"crUser"`
			CRPass *string `json:"crPass"`
			CRURL  *string `json:"crUrl"`
		}
		if err := readJSON(r, &req); err != nil {
			writeErr(w, 400, "bad JSON: %v", err)
			return
		}
		a.st.Update(id, func(d *Device) {
			d.CRUser = req.CRUser
			if req.CRPass != nil {
				d.CRPass = *req.CRPass
			}
			if req.CRURL != nil {
				d.ConnReqURL = strings.TrimSpace(*req.CRURL)
			}
		})
		writeJSON(w, 200, map[string]bool{"ok": true})
	case act == "view" && len(rest) == 2 && r.Method == http.MethodGet:
		if rest[1] != "wan" && groupByKey(rest[1]) == nil {
			writeErr(w, 404, "unknown view %q", rest[1])
			return
		}
		a.view(w, id, rest[1])
	case act == "params" && r.Method == http.MethodGet:
		a.params(w, r, id)
	case act == "tasks" && len(rest) == 1 && r.Method == http.MethodGet:
		a.tasks(w, id)
	case act == "tasks" && len(rest) == 3 && rest[2] == "cancel" && post:
		tid, _ := strconv.ParseInt(rest[1], 10, 64)
		a.st.UpdateTask(id, tid, func(d *Device, t *Task) {
			if t.State == "pending" || t.State == "running" {
				t.State, t.Error = "cancelled", "cancelled on the page"
			}
		})
		writeJSON(w, 200, map[string]bool{"ok": true})
	case act == "wan" && len(rest) == 2 && rest[1] == "options" && r.Method == http.MethodGet:
		var o WANOptions
		a.st.View(id, func(d *Device) { o = wanOptions(d) })
		writeJSON(w, 200, o)
	case post:
		a.action(w, r, id, rest)
	default:
		writeErr(w, 404, "no such endpoint")
	}
}

func (a *API) view(w http.ResponseWriter, id, key string) {
	var insts []ViewInstance
	var root string
	read := int64(-1) // seconds since the oldest of these values was read
	a.st.View(id, func(d *Device) {
		root = d.Root
		insts = viewOf(d, key)
		for _, i := range insts {
			for _, f := range i.Fields {
				if p := d.Params[f.Name]; p != nil && p.U > 0 && !isSecretName(f.Name) {
					read = max(read, time.Now().Unix()-p.U)
				}
			}
		}
	})
	writeJSON(w, 200, map[string]any{"group": key, "root": root, "instances": insts, "readAgo": read})
}

func (a *API) params(w http.ResponseWriter, r *http.Request, id string) {
	prefix, q := r.URL.Query().Get("prefix"), strings.ToLower(r.URL.Query().Get("q"))
	type row struct {
		Name     string `json:"name"`
		Value    string `json:"value"`
		Type     string `json:"type"`
		Writable int    `json:"writable"` // 0 unknown 1 yes 2 no
		Object   bool   `json:"object"`
		Secret   bool   `json:"secret"`
	}
	var rows []row
	total := 0
	a.st.View(id, func(d *Device) {
		total = len(d.Params)
		for n, p := range d.Params {
			if prefix != "" && !strings.HasPrefix(n, prefix) {
				continue
			}
			if q != "" && !strings.Contains(strings.ToLower(n), q) && !strings.Contains(strings.ToLower(p.V), q) {
				continue
			}
			rows = append(rows, row{n, p.V, p.T, int(p.W), strings.HasSuffix(n, "."), isSecretName(n)})
		}
	})
	sort.Slice(rows, func(i, j int) bool { return naturalLess(rows[i].Name, rows[j].Name) })
	truncated := false
	if len(rows) > 2000 {
		rows, truncated = rows[:2000], true
	}
	if rows == nil {
		rows = []row{}
	}
	writeJSON(w, 200, map[string]any{"total": total, "truncated": truncated, "params": rows})
}

func (a *API) tasks(w http.ResponseWriter, id string) {
	out := []*Task{}
	a.st.View(id, func(d *Device) {
		for i := len(d.Tasks) - 1; i >= 0 && len(out) < 40; i-- {
			out = append(out, maskTask(d.Tasks[i]))
		}
	})
	writeJSON(w, 200, out)
}

// refreshOp re-reads what was just written (never fails the task if it can't).
func refreshOp(ps []cwmp.ParamValue) Op {
	op := Op{Kind: "getprefix"}
	for _, p := range ps {
		if !isSecretName(p.Name) {
			op.Paths = append(op.Paths, p.Name)
		}
	}
	return op
}

func (a *API) action(w http.ResponseWriter, r *http.Request, id string, rest []string) {
	act := strings.Join(rest, "/")
	var root string
	a.st.View(id, func(d *Device) { root = d.Root })

	switch act {
	case "connect":
		if err := a.eng.ConnectionRequest(id); err != nil {
			writeJSON(w, 200, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		writeJSON(w, 200, map[string]any{"ok": true})

	case "discover":
		var req struct{ Connect bool }
		_ = readJSON(r, &req)
		a.queue(w, id, "Discover parameter tree", []Op{{Kind: "getnames", Path: root}, {Kind: "getall"}}, req.Connect)

	case "set":
		var req struct {
			Params  map[string]string `json:"params"`
			Title   string            `json:"title"`
			Connect bool              `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil || len(req.Params) == 0 {
			writeErr(w, 400, "body must be {\"params\": {name: value, ...}}")
			return
		}
		var ps []cwmp.ParamValue
		var bad error
		a.st.View(id, func(d *Device) {
			names := make([]string, 0, len(req.Params))
			for n := range req.Params {
				names = append(names, n)
			}
			sort.Strings(names)
			for _, n := range names {
				if !strings.HasPrefix(n, d.Root) || strings.HasSuffix(n, ".") {
					bad = fmt.Errorf("%q is not a settable parameter path under %s", n, d.Root)
					return
				}
				if p := d.Params[n]; p != nil && p.W == 2 {
					bad = fmt.Errorf("%s is read-only on this device", n)
					return
				}
				typ := typeFor(d, n)
				v, err := normalizeValue(typ, req.Params[n])
				if err != nil {
					bad = fmt.Errorf("%s: %v", n, err)
					return
				}
				ps = append(ps, cwmp.ParamValue{Name: n, Value: v, Type: typ})
				// a VLAN number does nothing while the switch beside it is off
				if conn := connRe.FindString(n); conn != "" || connDevRe.MatchString(n) {
					if conn == "" {
						conn = connDevRe.FindString(n)
					}
					if vid, mode := vlanOf(d, conn); vid == n && mode != "" && req.Params[mode] == "" && val(d, mode) != "" {
						m, t := vlanOn(d, mode)
						if v == "0" {
							m = "0"
						} else if isOn(val(d, mode)) || val(d, mode) != "0" && t != "xsd:boolean" {
							continue
						}
						ps = append(ps, cwmp.ParamValue{Name: mode, Value: m, Type: t})
					}
				}
			}
		})
		if bad != nil {
			writeErr(w, 400, "%v", bad)
			return
		}
		title := req.Title
		if title == "" {
			title = fmt.Sprintf("Set %d parameter(s)", len(ps))
			if len(ps) == 1 {
				title = "Set " + strings.TrimPrefix(ps[0].Name, root)
			}
		}
		a.queue(w, id, title, []Op{{Kind: "set", Params: ps}, refreshOp(ps)}, req.Connect)

	case "refresh":
		var req struct {
			Group   string   `json:"group"`
			Paths   []string `json:"paths"`
			Connect bool     `json:"connect"`
		}
		_ = readJSON(r, &req)
		paths := req.Paths
		if req.Group == "wan" || groupByKey(req.Group) != nil {
			seen := map[string]bool{}
			a.st.View(id, func(d *Device) {
				for _, inst := range viewOf(d, req.Group) {
					for _, f := range append(inst.Fields, inst.Extra...) {
						if p := f.Name[:strings.LastIndex(f.Name, ".")+1]; !seen[p] {
							seen[p] = true
							paths = append(paths, p)
						}
					}
				}
			})
		}
		if len(paths) == 0 {
			writeErr(w, 400, "nothing to refresh (give a group or paths)")
			return
		}
		// the page does this at every look, so only the newest one stays in the history
		busy := false
		a.st.Update(id, func(d *Device) {
			var kept []*Task
			for _, t := range d.Tasks {
				open := t.State == "pending" || t.State == "running"
				busy = busy || open && t.Title == refreshTitle
				if open || t.Title != refreshTitle {
					kept = append(kept, t)
				}
			}
			d.Tasks = kept
		})
		if busy {
			writeErr(w, 409, "they are being read already")
			return
		}
		a.queue(w, id, refreshTitle, []Op{{Kind: "getprefix", Paths: paths}}, req.Connect)

	case "wifi/security":
		var req struct {
			Path     string `json:"path"`
			Mode     string `json:"mode"`
			Password string `json:"password"`
			Connect  bool   `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil {
			writeErr(w, 400, "bad JSON: %v", err)
			return
		}
		var ps []cwmp.ParamValue
		var bad error
		a.st.View(id, func(d *Device) { ps, bad = wifiSecurityParams(d, req.Path, req.Mode, req.Password) })
		if bad != nil {
			writeErr(w, 400, "%v", bad)
			return
		}
		a.queue(w, id, "Wi-Fi security: "+req.Mode, []Op{{Kind: "set", Params: ps}, refreshOp(ps)}, req.Connect)

	case "wan/create":
		var req struct {
			WANCreateReq
			Connect bool `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil {
			writeErr(w, 400, "bad JSON: %v", err)
			return
		}
		var ops []Op
		var bad error
		a.st.View(id, func(d *Device) { ops, bad = buildWANCreate(d, req.WANCreateReq) })
		if bad != nil {
			writeErr(w, 400, "%v", bad)
			return
		}
		a.queueMod(w, id, fmt.Sprintf("Create WAN profile %s (%s)", req.Name, req.Type), ops, req.Connect, func(t *Task) { t.Undo = true })

	case "wan/delete":
		var req struct {
			Path    string `json:"path"`
			Connect bool   `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil {
			writeErr(w, 400, "bad JSON: %v", err)
			return
		}
		var ops []Op
		var bad error
		a.st.View(id, func(d *Device) { ops, bad = buildWANDelete(d, req.Path) })
		if bad != nil {
			writeErr(w, 400, "%v", bad)
			return
		}
		a.queue(w, id, "Delete WAN profile "+strings.TrimPrefix(req.Path, root), ops, req.Connect)

	case "object/add", "object/delete":
		var req struct {
			Path    string `json:"path"`
			Connect bool   `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil || !strings.HasPrefix(req.Path, root) || !strings.HasSuffix(req.Path, ".") {
			writeErr(w, 400, "path must be an object path under %s ending in a dot", root)
			return
		}
		if act == "object/add" {
			a.queue(w, id, "Add object "+strings.TrimPrefix(req.Path, root), []Op{{Kind: "add", Path: req.Path}, {Kind: "getnames", Path: req.Path}}, req.Connect)
		} else {
			a.queue(w, id, "Delete object "+strings.TrimPrefix(req.Path, root), []Op{{Kind: "del", Path: req.Path}}, req.Connect)
		}

	case "provision":
		var req struct {
			Interval int    `json:"interval"`
			CRUser   string `json:"crUser"`
			CRPass   string `json:"crPass"`
			Connect  bool   `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil || req.CRUser == "" || req.CRPass == "" {
			writeErr(w, 400, "crUser and crPass are required")
			return
		}
		if req.Interval == 0 {
			req.Interval = 300
		}
		if req.Interval < 30 || req.Interval > 86400 {
			writeErr(w, 400, "interval must be 30..86400 seconds")
			return
		}
		ms := root + "ManagementServer."
		ps := []cwmp.ParamValue{
			{Name: ms + "PeriodicInformEnable", Value: "1", Type: "xsd:boolean"},
			{Name: ms + "PeriodicInformInterval", Value: strconv.Itoa(req.Interval), Type: "xsd:unsignedInt"},
			{Name: ms + "ConnectionRequestUsername", Value: req.CRUser, Type: "xsd:string"},
			{Name: ms + "ConnectionRequestPassword", Value: req.CRPass, Type: "xsd:string"},
		}
		// The new login is adopted only after the device accepted it; until then
		// the poke that delivers it must still use the old one.
		a.queueMod(w, id, "Provision periodic inform and connection-request login", []Op{{Kind: "set", Params: ps}}, req.Connect,
			func(t *Task) { t.SetCR = &CRCreds{User: req.CRUser, Pass: req.CRPass} })

	case "reboot":
		var req struct{ Connect bool }
		_ = readJSON(r, &req)
		a.queue(w, id, "Reboot", []Op{{Kind: "reboot"}}, req.Connect)

	case "factory-reset":
		var req struct {
			Confirm bool `json:"confirm"`
			Connect bool `json:"connect"`
		}
		_ = readJSON(r, &req)
		if !req.Confirm {
			writeErr(w, 400, "factory reset erases the device configuration; send {\"confirm\": true}")
			return
		}
		a.queue(w, id, "Factory reset", []Op{{Kind: "factoryreset"}}, req.Connect)

	case "download":
		var req struct {
			URL      string `json:"url"`
			User     string `json:"user"`
			Pass     string `json:"pass"`
			FileType string `json:"fileType"`
			Target   string `json:"target"`
			Confirm  bool   `json:"confirm"`
			Connect  bool   `json:"connect"`
		}
		if err := readJSON(r, &req); err != nil || !(strings.HasPrefix(req.URL, "http://") || strings.HasPrefix(req.URL, "https://") || strings.HasPrefix(req.URL, "ftp://")) {
			writeErr(w, 400, "url must start with http://, https:// or ftp://")
			return
		}
		if !req.Confirm {
			writeErr(w, 400, "a firmware or config download can brick a device; send {\"confirm\": true}")
			return
		}
		a.queue(w, id, "Download "+req.URL, []Op{{Kind: "download", URL: req.URL, User: req.User, Pass: req.Pass, FileType: req.FileType, Target: req.Target}}, req.Connect)

	default:
		writeErr(w, 404, "no such endpoint")
	}
}
