// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package main

import (
	"fmt"
	"net"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"tr069acs/internal/cwmp"
)

// The newer data model, TR-181 ("Device."). What is one object in TR-098 is spread over several here: a WiFi is an SSID, an AccessPoint and a
// Radio, a WAN profile is an IP.Interface with a DHCP client, a PPP.Interface, a route and a NAT entry, tied together by references. The views
// put them together again, with the same roles as in TR-098, so the page is the same for both.

const dev181 = "Device."

func is181(d *Device) bool { return d.Root == dev181 }

func val(d *Device, name string) string {
	if p := d.Params[name]; p != nil {
		return p.V
	}
	return ""
}

func isOn(v string) bool { return v == "1" || strings.EqualFold(v, "true") }

// instances lists "table1.", "table2." ... of a table such as "Device.WiFi.SSID."
func instances(d *Device, table string) []string {
	seen := map[string]bool{}
	for n := range d.Params {
		if !strings.HasPrefix(n, table) {
			continue
		}
		num, _, dot := strings.Cut(n[len(table):], ".")
		if dot && digitsRe.MatchString(num) {
			seen[table+num+"."] = true
		}
	}
	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	sort.Slice(out, func(i, j int) bool { return naturalLess(out[i], out[j]) })
	return out
}

// refs are the paths in a reference: one or a list, with or without the last dot
func refs(v string) []string {
	var out []string
	for _, p := range strings.Split(v, ",") {
		if p = strings.TrimSuffix(strings.TrimSpace(p), "."); p != "" {
			out = append(out, p+".")
		}
	}
	return out
}

func refersTo(v, path string) bool { return contains(refs(v), path) }

// find returns the first entry of a table whose reference leaf points to path
func find(d *Device, table, leaf, path string) string {
	for _, i := range instances(d, table) {
		if refersTo(val(d, i+leaf), path) {
			return i
		}
	}
	return ""
}

type fieldAdder struct {
	d    *Device
	inst *ViewInstance
}

func (a fieldAdder) add(name, role, label, typ string, enum []string, flags string) {
	p := a.d.Params[name]
	if p == nil || strings.HasSuffix(name, ".") {
		return
	}
	if p.T != "" && p.T != "object" {
		typ = kindOf(p.T)
	}
	a.inst.Fields = append(a.inst.Fields, ViewField{Name: name, Key: name[strings.LastIndex(name, ".")+1:], Role: role, Label: label, Value: p.V, Type: typ,
		Writable: !strings.Contains(flags, "r") && writableOf(p, true), Secret: strings.Contains(flags, "s"), Enum: enum})
}

func view181(d *Device, key string) []ViewInstance {
	out := []ViewInstance{}
	switch key {
	case "wifi":
		for i, ssid := range instances(d, "Device.WiFi.SSID.") {
			ap := find(d, "Device.WiFi.AccessPoint.", "SSIDReference", ssid)
			if aps := instances(d, "Device.WiFi.AccessPoint."); ap == "" && i < len(aps) && val(d, aps[i]+"SSIDReference") == "" {
				ap = aps[i]
			}
			if ap == "" { // the side of a repeater that connects to another router: nothing to set here
				continue
			}
			radio := ""
			if r := refs(val(d, ssid+"LowerLayers")); len(r) > 0 {
				radio = r[0]
			}
			inst := ViewInstance{Path: ssid, Title: strings.TrimPrefix(ssid, d.Root), Fields: []ViewField{}, Extra: []ViewField{}}
			a := fieldAdder{d, &inst}
			a.add(ssid+"Enable", "enabled", "Enabled", boolT, nil, "")
			a.add(ap+"Enable", "enabled2", "Access point enabled", boolT, nil, "")
			a.add(ssid+"SSID", "ssid", "Name (SSID)", strT, nil, "")
			a.add(ap+"Security.KeyPassphrase", "password", "Password", strT, nil, "s")
			a.add(ap+"SSIDAdvertisementEnabled", "visible", "Name visible", boolT, nil, "")
			if radio != "" {
				a.add(radio+"Enable", "radio", "Radio on", boolT, nil, "")
				a.add(radio+"Channel", "channel", "Channel", uintT, nil, "")
				a.add(radio+"AutoChannelEnable", "auto", "Automatic channel", boolT, nil, "")
				a.add(radio+"OperatingChannelBandwidth", "width", "Channel width", strT, nil, "")
				a.add(radio+"TransmitPower", "power", "Power (%)", intT, nil, "")
				a.add(radio+"OperatingStandards", "standard", "Standard", strT, nil, "")
				a.add(radio+"RegulatoryDomain", "country", "Country", strT, nil, "")
				a.add(radio+"OperatingFrequencyBand", "band", "Band", strT, nil, "r")
				a.add(radio+"PossibleChannels", "channels", "Possible channels", strT, nil, "r")
			}
			a.add(ap+"IsolationEnable", "isolation", "Clients can't see each other", boolT, nil, "")
			a.add(ap+"WMMEnable", "", "WMM", boolT, nil, "")
			a.add(ssid+"Status", "status", "Status", strT, nil, "r")
			a.add(ssid+"BSSID", "mac", "MAC address", strT, nil, "r")
			a.add(ap+"AssociatedDeviceNumberOfEntries", "clients", "Clients connected", uintT, nil, "r")
			inst.Security = security181(d, ap)
			out = append(out, inst)
		}
	case "ethernet":
		for _, e := range instances(d, "Device.Ethernet.Interface.") {
			inst := ViewInstance{Path: e, Title: strings.TrimPrefix(e, d.Root), Fields: []ViewField{}, Extra: []ViewField{}}
			a := fieldAdder{d, &inst}
			a.add(e+"Enable", "enabled", "Enabled", boolT, nil, "")
			a.add(e+"MaxBitRate", "speed", "Speed (Mbps)", intT, []string{"-1", "10", "100", "1000"}, "")
			a.add(e+"DuplexMode", "duplex", "Duplex", strT, []string{"Auto", "Half", "Full"}, "")
			a.add(e+"Status", "status", "Status", strT, nil, "r")
			a.add(e+"Name", "port", "Interface", strT, nil, "r")
			a.add(e+"CurrentBitRate", "rate", "Speed now (Mbps)", uintT, nil, "r")
			a.add(e+"MACAddress", "mac", "MAC address", strT, nil, "r")
			a.add(e+"Upstream", "wanport", "WAN port", boolT, nil, "r")
			out = append(out, inst)
		}
	case "wan":
		for _, w := range wans181(d) {
			inst := ViewInstance{Path: w.ip, Title: strings.TrimPrefix(w.ip, d.Root), Fields: []ViewField{}, Extra: []ViewField{}, Kind: w.kind, Deletable: true}
			if p := d.Params[w.ip]; p != nil && p.W == 2 {
				inst.Deletable = false
			}
			a := fieldAdder{d, &inst}
			a.add(w.ip+"Enable", "enabled", "Enabled", boolT, nil, "")
			a.add(w.ip+"Alias", "name", "Name", strT, nil, "")
			if w.ppp != "" {
				a.add(w.ppp+"Username", "username", "PPPoE username", strT, nil, "")
				a.add(w.ppp+"Password", "password", "PPPoE password", strT, nil, "s")
				a.add(w.ppp+"PPPoE.ServiceName", "service", "Service name", strT, nil, "")
				a.add(w.ppp+"MaxMRUSize", "mru", "MRU", uintT, nil, "")
				a.add(w.ppp+"ConnectionStatus", "status", "Status", strT, nil, "r")
				a.add(w.ppp+"LastConnectionError", "error", "Last error", strT, nil, "r")
			}
			ro := "r"
			if w.kind == "static" {
				ro = ""
			}
			a.add(w.addr+"IPAddress", "ip", "IP address", strT, nil, ro)
			a.add(w.addr+"SubnetMask", "mask", "Subnet mask", strT, nil, ro)
			a.add(w.route+"GatewayIPAddress", "gateway", "Gateway", strT, nil, ro)
			a.add(w.nat+"Enable", "nat", "NAT", boolT, nil, "")
			a.add(w.vlan+"VLANID", "vlan", "VLAN ID", uintT, nil, "")
			a.add(w.ip+"MaxMTUSize", "mtu", "MTU", uintT, nil, "")
			if w.ppp == "" {
				a.add(w.ip+"Status", "status", "Status", strT, nil, "r")
			}
			out = append(out, inst)
		}
	}
	return out
}

// ---------------------------------------------------------------- WiFi security

var modes181 = [][2]string{{"open", "None"}, {"wpa2", "WPA2-Personal"}, {"wpa-wpa2", "WPA-WPA2-Personal"}, {"wpa", "WPA-Personal"},
	{"wpa3", "WPA3-Personal"}, {"wpa2-wpa3", "WPA3-Personal-Transition"}}

func security181(d *Device, ap string) *Security {
	cur, ok := d.Params[ap+"Security.ModeEnabled"]
	if !ok {
		return nil
	}
	s := &Security{Path: ap, Mode: "other", Raw: cur.V}
	sup := val(d, ap+"Security.ModesSupported")
	for _, m := range modes181 {
		if cur.V == m[1] {
			s.Mode = m[0]
		}
		if sup == "" && m[0] != "wpa3" && m[0] != "wpa2-wpa3" || contains(splitList(sup), m[1]) {
			s.Modes = append(s.Modes, m[0])
		}
	}
	return s
}

func splitList(s string) []string {
	var out []string
	for _, x := range strings.Split(s, ",") {
		out = append(out, strings.TrimSpace(x))
	}
	return out
}

func wifiSecurity181(d *Device, ap, mode, password string) ([]cwmp.ParamValue, error) {
	s := security181(d, ap)
	if s == nil {
		return nil, fmt.Errorf("%q is not a WiFi access point of this device", ap)
	}
	if !contains(s.Modes, mode) {
		return nil, fmt.Errorf("the device does not offer the security mode %q", mode)
	}
	var ps []cwmp.ParamValue
	for _, m := range modes181 {
		if m[0] == mode {
			ps = append(ps, cwmp.ParamValue{Name: ap + "Security.ModeEnabled", Value: m[1], Type: "xsd:string"})
		}
	}
	if mode == "open" {
		return ps, nil
	}
	if err := checkPassphrase(password); err != nil {
		return nil, err
	}
	if d.Params[ap+"Security.KeyPassphrase"] == nil {
		return nil, fmt.Errorf("this WiFi has no password setting")
	}
	ps = append(ps, cwmp.ParamValue{Name: ap + "Security.KeyPassphrase", Value: password, Type: "xsd:string"})
	if strings.Contains(mode, "wpa3") && d.Params[ap+"Security.SAEPassphrase"] != nil {
		ps = append(ps, cwmp.ParamValue{Name: ap + "Security.SAEPassphrase", Value: password, Type: "xsd:string"})
	}
	return ps, nil
}

// ---------------------------------------------------------------- WAN

type wan181 struct{ ip, kind, ppp, vlan, link, dhcp, addr, nat, route string }

func layer(p string) string { // Device.PPP.Interface.1. -> PPP.Interface
	f := strings.Split(p, ".")
	if len(f) < 4 {
		return ""
	}
	return f[1] + "." + f[2]
}

func defaultRoute(d *Device, ip string) string {
	for _, r := range instances(d, "Device.Routing.Router.") {
		for _, f := range instances(d, r+"IPv4Forwarding.") {
			dst := val(d, f+"DestIPAddress")
			if (dst == "" || dst == "0.0.0.0") && refersTo(val(d, f+"Interface"), ip) {
				return f
			}
		}
	}
	return ""
}

// wans181 finds the IP interfaces that lead to the internet: over PPP, with a DHCP client, NAT or the default route, or on a WAN port.
func wans181(d *Device) []wan181 {
	var out []wan181
	for _, ip := range instances(d, "Device.IP.Interface.") {
		w := wan181{ip: ip}
		up, bridged := false, false
		q := refs(val(d, ip+"LowerLayers"))
		for i := 0; i < len(q) && i < 12; i++ {
			switch layer(q[i]) {
			case "PPP.Interface":
				w.ppp = q[i]
			case "Ethernet.VLANTermination":
				w.vlan = q[i]
			case "Ethernet.Link":
				w.link = q[i]
			case "Bridging.Bridge":
				bridged = true
				continue
			case "Ethernet.Interface":
				up = up || isOn(val(d, q[i]+"Upstream"))
				if w.link == "" {
					w.link = q[i]
				}
			case "Optical.Interface", "PON.ONU", "GPON.ONU":
				up = true
			}
			q = append(q, refs(val(d, q[i]+"LowerLayers"))...)
		}
		if bridged && w.ppp == "" { // the home network, or an access point that is a bridge
			continue
		}
		w.dhcp = find(d, "Device.DHCPv4.Client.", "Interface", ip)
		w.nat = find(d, "Device.NAT.InterfaceSetting.", "Interface", ip)
		w.route = defaultRoute(d, ip)
		if w.ppp == "" && w.dhcp == "" && w.nat == "" && w.route == "" && !up {
			continue
		}
		if a := instances(d, ip+"IPv4Address."); len(a) > 0 {
			w.addr = a[0]
		}
		w.kind = "static"
		if w.ppp != "" {
			w.kind = "pppoe"
		} else if w.dhcp != "" && (isOn(val(d, w.dhcp+"Enable")) || val(d, w.addr+"AddressingType") == "DHCP") {
			w.kind = "dhcp"
		}
		out = append(out, w)
	}
	return out
}

func buildWANCreate181(d *Device, r WANCreateReq) ([]Op, error) {
	// the port to put it on: the one of a WAN that is there, else the port that says it is the WAN port
	link := ""
	for _, w := range wans181(d) {
		if w.link != "" {
			link = w.link
			break
		}
	}
	if link == "" {
		for _, e := range instances(d, "Device.Ethernet.Interface.") {
			if isOn(val(d, e+"Upstream")) {
				link = e
				for _, l := range instances(d, "Device.Ethernet.Link.") {
					if refersTo(val(d, l+"LowerLayers"), e) {
						link = l
					}
				}
				break
			}
		}
	}
	if link == "" {
		return nil, fmt.Errorf("this device has no WAN port that a profile could use (is it a pure access point?)")
	}
	needs := map[string]string{"dhcp": "Device.DHCPv4.Client.", "pppoe": "Device.PPP.Interface.", "static": "Device.Routing.Router.1.IPv4Forwarding."}
	if d.Params[needs[r.Type]] == nil {
		return nil, fmt.Errorf("this device does not offer %s profiles over TR-069", strings.ToUpper(r.Type))
	}
	on := map[bool]string{true: "1", false: "0"}
	en := on[boolPtr(r.Enable, true)]
	var ops []Op
	// add makes an entry and fills it. A value that starts with "=" is a reference to an entry made before, for example "=Device.IP.Interface.${ip}."
	add := func(table, v string, kv ...string) string {
		ops = append(ops, Op{Kind: "add", Path: table, Save: v})
		inst := table + "${" + v + "}."
		op := Op{Kind: "set"}
		for i := 0; i+2 < len(kv); i += 3 {
			value := kv[i+2]
			if strings.HasPrefix(value, "=") {
				value = value[1:]
				op.Refs = append(op.Refs, len(op.Params))
			}
			op.Params = append(op.Params, cwmp.ParamValue{Name: inst + kv[i], Type: "xsd:" + kv[i+1], Value: value})
		}
		ops = append(ops, op)
		return inst
	}
	ref := func(p string) string { return "=" + trimLike(d, p) }
	low := link
	if r.VLAN > 0 {
		if d.Params["Device.Ethernet.VLANTermination."] == nil {
			return nil, fmt.Errorf("this device does not offer VLANs over TR-069")
		}
		low = add("Device.Ethernet.VLANTermination.", "vl", "LowerLayers", "string", ref(low), "VLANID", "unsignedInt", strconv.Itoa(r.VLAN), "Enable", "boolean", "1")
	}
	if r.Type == "pppoe" {
		kv := []string{"LowerLayers", "string", ref(low), "Username", "string", r.Username, "Password", "string", r.Password}
		if r.MTU > 0 {
			kv = append(kv, "MaxMRUSize", "unsignedInt", strconv.Itoa(r.MTU))
		}
		if r.Service != "" {
			kv = append(kv, "PPPoE.ServiceName", "string", r.Service)
		}
		low = add("Device.PPP.Interface.", "pp", append(kv, "Enable", "boolean", en)...)
	}
	kv := []string{"LowerLayers", "string", ref(low), "Alias", "string", r.Name}
	if r.MTU > 0 && r.Type != "pppoe" {
		kv = append(kv, "MaxMTUSize", "unsignedInt", strconv.Itoa(r.MTU))
	}
	ip := add("Device.IP.Interface.", "ip", append(kv, "Enable", "boolean", en)...)
	switch r.Type {
	case "dhcp":
		add("Device.DHCPv4.Client.", "dc", "Interface", "string", ref(ip), "Enable", "boolean", "1")
	case "static":
		add(ip+"IPv4Address.", "ad", "IPAddress", "string", r.IP, "SubnetMask", "string", r.Mask, "Enable", "boolean", "1")
		add("Device.Routing.Router.1.IPv4Forwarding.", "rt", "GatewayIPAddress", "string", r.Gateway, "Interface", "string", ref(ip), "Enable", "boolean", "1")
	}
	if boolPtr(r.NAT, true) && d.Params["Device.NAT.InterfaceSetting."] != nil {
		add("Device.NAT.InterfaceSetting.", "na", "Interface", "string", ref(ip), "Enable", "boolean", "1")
	}
	if r.DNS != "" && d.Params["Device.DNS.Client.Server."] != nil {
		for i, s := range splitList(r.DNS) {
			add("Device.DNS.Client.Server.", "dn"+strconv.Itoa(i), "DNSServer", "string", s, "Interface", "string", ref(ip), "Enable", "boolean", "1")
		}
	}
	return append(ops, rereadAll(d)...), nil
}

// trimLike writes a reference the way the device writes its own: with or without the last dot
func trimLike(d *Device, p string) string {
	for _, i := range instances(d, "Device.IP.Interface.") {
		if v := val(d, i+"LowerLayers"); v != "" {
			if strings.HasSuffix(v, ".") {
				return p
			}
			break
		}
	}
	return strings.TrimSuffix(p, ".")
}

// rereadAll reads the tables again that a WAN profile consists of
func rereadAll(d *Device) []Op {
	var ops []Op
	var all []string
	for _, t := range []string{"Device.Ethernet.VLANTermination.", "Device.PPP.Interface.", "Device.IP.Interface.", "Device.DHCPv4.Client.", "Device.NAT.InterfaceSetting.", "Device.Routing.Router.1."} {
		if d.Params[t] != nil {
			ops = append(ops, Op{Kind: "getnames", Path: t})
			all = append(all, t)
		}
	}
	return append(ops, Op{Kind: "getprefix", Paths: all})
}

// buildWANDelete removes a profile with everything that belongs to it, the parts that others use first
func buildWANDelete(d *Device, path string) ([]Op, error) {
	if !is181(d) {
		if !groupByKey("wanip").Re.MatchString(path) && !groupByKey("wanppp").Re.MatchString(path) || !strings.HasSuffix(path, ".") {
			return nil, fmt.Errorf("%q is not a WAN profile", path)
		}
		return []Op{{Kind: "del", Path: path}}, nil
	}
	for _, w := range wans181(d) {
		if w.ip != path {
			continue
		}
		var ops []Op
		for _, p := range []string{w.route, w.nat, w.dhcp, w.ip, w.ppp, w.vlan} {
			if n := d.Params[p]; p == "" || n != nil && n.W == 2 {
				continue
			}
			shared := false // a VLAN or PPP link that another interface uses as well
			for _, o := range wans181(d) {
				shared = shared || o.ip != w.ip && (o.ppp == p || o.vlan == p)
			}
			if !shared {
				ops = append(ops, Op{Kind: "del", Path: p})
			}
		}
		return ops, nil
	}
	return nil, fmt.Errorf("%q is not a WAN profile", path)
}

// ---------------------------------------------------------------- both models

type Security struct {
	Path  string   `json:"path"`
	Mode  string   `json:"mode"` // open wpa wpa2 wpa-wpa2 wpa3 wpa2-wpa3 other
	Raw   string   `json:"raw"`
	Modes []string `json:"modes"`
}

var hexKeyRe = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)

func checkPassphrase(p string) error {
	if hexKeyRe.MatchString(p) {
		return nil
	}
	if len(p) < 8 || len(p) > 63 {
		return fmt.Errorf("the password must have 8 to 63 characters")
	}
	for _, c := range p {
		if c < 32 || c > 126 {
			return fmt.Errorf("the password may only have English letters, digits and signs")
		}
	}
	return nil
}

func security098(d *Device, prefix string) *Security {
	b, ok := d.Params[prefix+"BeaconType"]
	if !ok {
		return nil
	}
	s := &Security{Path: prefix, Mode: "other", Raw: b.V, Modes: []string{"open", "wpa2", "wpa-wpa2", "wpa"}}
	switch b.V {
	case "None":
		s.Mode = "open"
	case "Basic":
		if e := val(d, prefix+"BasicEncryptionModes"); e == "" || e == "None" {
			s.Mode = "open"
		}
	case "11i":
		s.Mode = "wpa2"
	case "WPAand11i", "WPA/WPA2":
		s.Mode = "wpa-wpa2"
	case "WPA":
		s.Mode = "wpa"
	}
	return s
}

// viewOf is what the page shows: wifi, ethernet, wan, mgmt or info
func viewOf(d *Device, key string) []ViewInstance {
	if is181(d) && (key == "wifi" || key == "ethernet" || key == "wan") {
		return view181(d, key)
	}
	if key != "wan" {
		out := buildView(d, groupByKey(key))
		if key == "wifi" {
			for i := range out {
				out[i].Security = security098(d, out[i].Path)
			}
		}
		return out
	}
	out := []ViewInstance{}
	for _, k := range []string{"wanip", "wanppp"} {
		for _, inst := range buildView(d, groupByKey(k)) {
			switch t := val(d, inst.Path+"ConnectionType"); {
			case strings.Contains(t, "Bridged"):
				inst.Kind = "bridge"
			case k == "wanppp":
				inst.Kind = "pppoe"
			case val(d, inst.Path+"AddressingType") == "Static":
				inst.Kind = "static"
			default:
				inst.Kind = "dhcp"
			}
			for i := range inst.Fields {
				if r := inst.Fields[i].Role; inst.Kind != "static" && k == "wanip" && (r == "ip" || r == "mask" || r == "gateway") {
					inst.Fields[i].Writable = false
				}
			}
			if id, _ := vlanOf(d, inst.Path); id != "" {
				fieldAdder{d, &inst}.add(id, "vlan", "VLAN ID", uintT, nil, "")
				for i := range inst.Extra {
					if inst.Extra[i].Name == id {
						inst.Extra = append(inst.Extra[:i], inst.Extra[i+1:]...)
						break
					}
				}
			}
			out = append(out, inst)
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return naturalLess(out[i].Path, out[j].Path) })
	return out
}

// Every brand has its own name for the VLAN in TR-098, in the connection itself or in the WANConnectionDevice above it: X_RTK_VlanMuxID with
// X_RTK_VlanEnable, X_CT-COM_VLANIDMark with X_CT-COM_VLANMode, X_CT-COM_WANGponLinkConfig.VLANIDMark with .Mode, X_HW_VLAN ...
var (
	vlanIDRe   = regexp.MustCompile(`(?i)(^|_)vlan(_?mux)?(_?id(mark)?)?$`)
	vlanModeRe = regexp.MustCompile(`(?i)(^|_)vlan_?(mode|enabled?)$`)
	connDevRe  = regexp.MustCompile(`^InternetGatewayDevice\.WANDevice\.\d+\.WANConnectionDevice\.\d+\.`)
	connRe     = regexp.MustCompile(`^InternetGatewayDevice\.WANDevice\.\d+\.WANConnectionDevice\.\d+\.WAN(IP|PPP)Connection\.\d+\.`)
)

// vlanIn looks for the VLAN number and its switch directly below prefix, and one level deeper when sub is set. The answers are relative names.
func vlanIn(d *Device, prefix string, sub bool) (id, mode string) {
	leaves := map[string]bool{}
	for n, p := range d.Params {
		if !strings.HasPrefix(n, prefix) || strings.HasSuffix(n, ".") || p.W == 2 {
			continue
		}
		rel := n[len(prefix):]
		dots := strings.Count(rel, ".")
		if dots == 0 || sub && dots == 1 && strings.HasPrefix(rel, "X_") {
			leaves[rel] = true
		}
	}
	last := func(r string) string { return r[strings.LastIndex(r, ".")+1:] }
	for r := range leaves {
		if vlanIDRe.MatchString(last(r)) && (id == "" || r < id) {
			id = r
		}
	}
	if id == "" {
		return "", ""
	}
	dir := id[:len(id)-len(last(id))]
	for r := range leaves {
		if strings.HasPrefix(r, dir) && !strings.Contains(r[len(dir):], ".") && (vlanModeRe.MatchString(last(r)) || dir != "" && last(r) == "Mode") && (mode == "" || r < mode) {
			mode = r
		}
	}
	return id, mode
}

// vlanOf gives the full names of the VLAN settings of a connection, "" when the device has none
func vlanOf(d *Device, conn string) (id, mode string) {
	for _, p := range []string{conn, connDevRe.FindString(conn)} {
		if p == "" {
			continue
		}
		if i, m := vlanIn(d, p, p != conn); i != "" {
			if m != "" {
				m = p + m
			}
			return p + i, m
		}
	}
	return "", ""
}

// vlanOn is the value that switches the VLAN on: 1 for a switch, 2 ("tag") for the mode of the China Telecom family, or what another connection has
func vlanOn(d *Device, mode string) (value, typ string) {
	p := d.Params[mode]
	if p != nil && p.T == "xsd:boolean" || strings.Contains(strings.ToLower(mode[strings.LastIndex(mode, ".")+1:]), "enable") {
		return "1", "xsd:boolean"
	}
	typ = "xsd:unsignedInt"
	if p != nil && p.T != "" {
		typ = p.T
	}
	leaf := mode[strings.LastIndex(mode, ".")+1:]
	for n, q := range d.Params {
		if strings.HasSuffix(n, "."+leaf) && connDevRe.MatchString(n) && q.V != "" && q.V != "0" {
			return q.V, typ
		}
	}
	return "2", typ
}

func validIPv4(s string) bool { ip := net.ParseIP(s); return ip != nil && ip.To4() != nil }

func validMask(s string) bool {
	ip := net.ParseIP(s)
	if ip == nil || ip.To4() == nil {
		return false
	}
	ones, bits := net.IPMask(ip.To4()).Size()
	return bits == 32 && ones > 0
}
