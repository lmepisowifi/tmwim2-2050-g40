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

// The TR-098 profile describes how the flat parameter list the device reported
// is presented as Wi-Fi radios, Ethernet ports, WAN connections and so on (the newer model is in tr181.go).
// It is data, not logic: adding a vendor leaf means adding one FieldDef.
// Parameters not listed here still appear under "other parameters" in each view.

type FieldDef struct {
	Key    string // leaf under the instance; "a|b" means "a if the device has it, else b"
	Label  string
	Type   string // string bool uint int
	Enum   []string
	Secret bool
	RO     bool
	Role   string // the same word for the same thing in both data models; the page builds its simple form from these
}

type GroupDef struct {
	Key       string
	Label     string
	Re        *regexp.Regexp // matches the instance prefix at the start of a name
	Fields    []FieldDef
	Deletable bool
}

const ig = `^InternetGatewayDevice\.`

var (
	boolT = "bool"
	strT  = "string"
	uintT = "uint"
	intT  = "int"
)

var groups = []*GroupDef{
	{
		Key: "wifi", Label: "Wi-Fi",
		Re: regexp.MustCompile(ig + `LANDevice\.\d+\.WLANConfiguration\.\d+\.`),
		Fields: []FieldDef{
			{Key: "Enable", Role: "enabled", Label: "Enabled", Type: boolT},
			{Key: "RadioEnabled", Role: "radio", Label: "Radio on", Type: boolT},
			{Key: "SSID", Role: "ssid", Label: "SSID", Type: strT},
			{Key: "PreSharedKey.1.KeyPassphrase|KeyPassphrase", Role: "password", Label: "Password", Type: strT, Secret: true},
			{Key: "SSIDAdvertisementEnabled", Role: "visible", Label: "Broadcast SSID", Type: boolT},
			{Key: "Channel", Role: "channel", Label: "Channel", Type: uintT},
			{Key: "AutoChannelEnable", Role: "auto", Label: "Auto channel", Type: boolT},
			{Key: "Standard", Role: "standard", Label: "Standard", Type: strT},
			{Key: "BeaconType", Label: "Security (BeaconType)", Type: strT, Enum: []string{"None", "Basic", "WPA", "11i", "WPAand11i"}},
			{Key: "IEEE11iAuthenticationMode", Label: "WPA2 authentication", Type: strT, Enum: []string{"PSKAuthentication", "EAPAuthentication"}},
			{Key: "IEEE11iEncryptionModes", Label: "WPA2 encryption", Type: strT, Enum: []string{"AESEncryption", "TKIPEncryption", "TKIPandAESEncryption"}},
			{Key: "WPAAuthenticationMode", Label: "WPA authentication", Type: strT, Enum: []string{"PSKAuthentication", "EAPAuthentication"}},
			{Key: "WPAEncryptionModes", Label: "WPA encryption", Type: strT, Enum: []string{"AESEncryption", "TKIPEncryption", "TKIPandAESEncryption"}},
			{Key: "TransmitPower", Role: "power", Label: "Transmit power (%)", Type: uintT},
			{Key: "WMMEnable", Label: "WMM", Type: boolT},
			{Key: "BandSteeringEnable", Label: "Band steering", Type: boolT},
			{Key: "MACAddressControlEnabled", Label: "MAC filtering", Type: boolT},
			{Key: "RegulatoryDomain", Role: "country", Label: "Regulatory domain", Type: strT},
			{Key: "Status", Role: "status", Label: "Status", Type: strT, RO: true},
			{Key: "BSSID", Role: "mac", Label: "BSSID", Type: strT, RO: true},
			{Key: "PossibleChannels", Role: "channels", Label: "Possible channels", Type: strT, RO: true},
			{Key: "TotalAssociations", Role: "clients", Label: "Clients connected", Type: uintT, RO: true},
		},
	},
	{
		Key: "ethernet", Label: "Ethernet ports",
		Re: regexp.MustCompile(ig + `LANDevice\.\d+\.LANEthernetInterfaceConfig\.\d+\.`),
		Fields: []FieldDef{
			{Key: "Enable", Role: "enabled", Label: "Enabled", Type: boolT},
			{Key: "MaxBitRate", Role: "speed", Label: "Max bit rate (Mbps)", Type: strT, Enum: []string{"Auto", "10", "100", "1000"}},
			{Key: "DuplexMode", Role: "duplex", Label: "Duplex", Type: strT, Enum: []string{"Auto", "Half", "Full"}},
			{Key: "MACAddressControlEnabled", Label: "MAC filtering", Type: boolT},
			{Key: "Status", Role: "status", Label: "Status", Type: strT, RO: true},
			{Key: "Name", Role: "port", Label: "Interface", Type: strT, RO: true},
			{Key: "MACAddress", Role: "mac", Label: "MAC address", Type: strT, RO: true},
		},
	},
	{
		Key: "wanip", Label: "WAN: IP / DHCP connections", Deletable: true,
		Re: regexp.MustCompile(ig + `WANDevice\.\d+\.WANConnectionDevice\.\d+\.WANIPConnection\.\d+\.`),
		Fields: []FieldDef{
			{Key: "Enable", Role: "enabled", Label: "Enabled", Type: boolT},
			{Key: "Name", Role: "name", Label: "Name", Type: strT},
			{Key: "ConnectionType", Label: "Connection type", Type: strT, Enum: []string{"IP_Routed", "IP_Bridged", "Unconfigured"}},
			{Key: "AddressingType", Label: "Addressing", Type: strT, Enum: []string{"DHCP", "Static"}},
			{Key: "NATEnabled", Role: "nat", Label: "NAT", Type: boolT},
			{Key: "ExternalIPAddress", Role: "ip", Label: "IP address", Type: strT},
			{Key: "SubnetMask", Role: "mask", Label: "Subnet mask", Type: strT},
			{Key: "DefaultGateway", Role: "gateway", Label: "Gateway", Type: strT},
			{Key: "DNSEnabled", Label: "Use DNS", Type: boolT},
			{Key: "DNSOverrideAllowed", Label: "DNS override", Type: boolT},
			{Key: "DNSServers", Role: "dns", Label: "DNS servers", Type: strT},
			{Key: "MaxMTUSize", Role: "mtu", Label: "MTU", Type: uintT},
			{Key: "ConnectionTrigger", Label: "Trigger", Type: strT},
			{Key: "ConnectionStatus", Role: "status", Label: "Status", Type: strT, RO: true},
			{Key: "Uptime", Label: "Uptime (s)", Type: uintT, RO: true},
			{Key: "LastConnectionError", Role: "error", Label: "Last error", Type: strT, RO: true},
			{Key: "MACAddress", Label: "MAC address", Type: strT, RO: true},
		},
	},
	{
		Key: "wanppp", Label: "WAN: PPPoE connections", Deletable: true,
		Re: regexp.MustCompile(ig + `WANDevice\.\d+\.WANConnectionDevice\.\d+\.WANPPPConnection\.\d+\.`),
		Fields: []FieldDef{
			{Key: "Enable", Role: "enabled", Label: "Enabled", Type: boolT},
			{Key: "Name", Role: "name", Label: "Name", Type: strT},
			{Key: "ConnectionType", Label: "Connection type", Type: strT, Enum: []string{"IP_Routed", "PPPoE_Bridged"}},
			{Key: "Username", Role: "username", Label: "PPPoE username", Type: strT},
			{Key: "Password", Role: "password", Label: "PPPoE password", Type: strT, Secret: true},
			{Key: "PPPoEServiceName", Role: "service", Label: "Service name", Type: strT},
			{Key: "PPPoEACName", Label: "AC name", Type: strT},
			{Key: "NATEnabled", Role: "nat", Label: "NAT", Type: boolT},
			{Key: "MaxMRUSize", Role: "mru", Label: "MRU", Type: uintT},
			{Key: "DNSEnabled", Label: "Use DNS", Type: boolT},
			{Key: "DNSServers", Role: "dns", Label: "DNS servers", Type: strT},
			{Key: "IdleDisconnectTime", Label: "Idle disconnect (s)", Type: uintT},
			{Key: "ConnectionTrigger", Label: "Trigger", Type: strT},
			{Key: "ConnectionStatus", Role: "status", Label: "Status", Type: strT, RO: true},
			{Key: "ExternalIPAddress", Role: "ip", Label: "IP address", Type: strT, RO: true},
			{Key: "Uptime", Label: "Uptime (s)", Type: uintT, RO: true},
			{Key: "LastConnectionError", Role: "error", Label: "Last error", Type: strT, RO: true},
		},
	},
	{
		Key: "mgmt", Label: "ACS / management",
		Re: regexp.MustCompile(`^(InternetGatewayDevice|Device)\.ManagementServer\.`),
		Fields: []FieldDef{
			{Key: "URL", Role: "url", Label: "ACS URL", Type: strT},
			{Key: "Username", Role: "user", Label: "ACS username", Type: strT},
			{Key: "Password", Role: "pass", Label: "ACS password", Type: strT, Secret: true},
			{Key: "PeriodicInformEnable", Role: "inform", Label: "Periodic inform", Type: boolT},
			{Key: "PeriodicInformInterval", Role: "interval", Label: "Inform interval (s)", Type: uintT},
			{Key: "ConnectionRequestUsername", Label: "Conn. request username", Type: strT},
			{Key: "ConnectionRequestPassword", Label: "Conn. request password", Type: strT, Secret: true},
			{Key: "STUNEnable", Label: "STUN", Type: boolT},
			{Key: "STUNServerAddress", Label: "STUN server", Type: strT},
			{Key: "STUNServerPort", Label: "STUN port", Type: uintT},
			{Key: "ConnectionRequestURL", Role: "crurl", Label: "Conn. request URL", Type: strT, RO: true},
			{Key: "NATDetected", Label: "NAT detected", Type: boolT, RO: true},
		},
	},
	{
		Key: "info", Label: "Device info",
		Re: regexp.MustCompile(`^(InternetGatewayDevice|Device)\.DeviceInfo\.`),
		Fields: []FieldDef{
			{Key: "Manufacturer", Role: "maker", Type: strT, Label: "Manufacturer", RO: true},
			{Key: "ModelName", Role: "model", Type: strT, Label: "Model", RO: true},
			{Key: "SerialNumber", Role: "serial", Type: strT, Label: "Serial", RO: true},
			{Key: "HardwareVersion", Role: "hardware", Type: strT, Label: "Hardware", RO: true},
			{Key: "SoftwareVersion", Role: "firmware", Type: strT, Label: "Firmware", RO: true},
			{Key: "UpTime", Role: "uptime", Type: uintT, Label: "Uptime (s)", RO: true},
		},
	},
}

func groupByKey(k string) *GroupDef {
	for _, g := range groups {
		if g.Key == k {
			return g
		}
	}
	return nil
}

// ---------------------------------------------------------------- views

type ViewField struct {
	Name     string   `json:"name"`
	Key      string   `json:"key"`
	Role     string   `json:"role,omitempty"`
	Label    string   `json:"label"`
	Value    string   `json:"value"`
	Type     string   `json:"type"`
	Writable bool     `json:"writable"`
	Secret   bool     `json:"secret,omitempty"`
	Enum     []string `json:"enum,omitempty"`
}

type ViewInstance struct {
	Path      string      `json:"path"`
	Title     string      `json:"title"`
	Fields    []ViewField `json:"fields"`
	Extra     []ViewField `json:"extra"`
	Deletable bool        `json:"deletable"`
	Kind      string      `json:"kind,omitempty"` // of a WAN profile: dhcp static pppoe bridge
	Security  *Security   `json:"security,omitempty"`
}

var numRe = regexp.MustCompile(`\d+|\D+`)

func naturalLess(a, b string) bool {
	pa, pb := numRe.FindAllString(a, -1), numRe.FindAllString(b, -1)
	for i := 0; i < len(pa) && i < len(pb); i++ {
		if pa[i] == pb[i] {
			continue
		}
		na, ea := strconv.Atoi(pa[i])
		nb, eb := strconv.Atoi(pb[i])
		if ea == nil && eb == nil {
			return na < nb
		}
		return pa[i] < pb[i]
	}
	return len(pa) < len(pb)
}

func xsdOf(t string) string {
	switch t {
	case "bool":
		return "xsd:boolean"
	case "uint":
		return "xsd:unsignedInt"
	case "int":
		return "xsd:int"
	}
	return "xsd:string"
}

func kindOf(xsd string) string {
	switch xsd {
	case "xsd:boolean":
		return "bool"
	case "xsd:unsignedInt", "xsd:unsignedLong":
		return "uint"
	case "xsd:int", "xsd:long":
		return "int"
	}
	return "string"
}

func writableOf(p *Param, def bool) bool {
	switch p.W {
	case 1:
		return true
	case 2:
		return false
	}
	return def
}

func buildView(d *Device, g *GroupDef) []ViewInstance {
	prefixes := map[string]bool{}
	for name := range d.Params {
		if m := g.Re.FindString(name); m != "" {
			prefixes[m] = true
		}
	}
	var list []string
	for p := range prefixes {
		list = append(list, p)
	}
	sort.Slice(list, func(i, j int) bool { return naturalLess(list[i], list[j]) })

	out := []ViewInstance{}
	for _, prefix := range list {
		inst := ViewInstance{Path: prefix, Title: strings.TrimPrefix(prefix, d.Root), Fields: []ViewField{}, Extra: []ViewField{}}
		if g.Deletable {
			inst.Deletable = true
			if p := d.Params[prefix]; p != nil && p.W == 2 {
				inst.Deletable = false
			}
		}
		used := map[string]bool{}
		for _, fd := range g.Fields {
			var name string
			for _, alt := range strings.Split(fd.Key, "|") {
				used[alt] = true
				if _, ok := d.Params[prefix+alt]; ok && name == "" {
					name = prefix + alt
				}
			}
			if name == "" {
				continue
			}
			p := d.Params[name]
			t := fd.Type
			if p.T != "" && p.T != "object" {
				t = kindOf(p.T)
			}
			inst.Fields = append(inst.Fields, ViewField{
				Name: name, Key: strings.TrimPrefix(name, prefix), Role: fd.Role, Label: fd.Label, Value: p.V, Type: t,
				Writable: !fd.RO && writableOf(p, true),
				Secret:   fd.Secret, Enum: fd.Enum,
			})
		}
		var extraNames []string
		for name := range d.Params {
			if !strings.HasPrefix(name, prefix) {
				continue
			}
			rest := name[len(prefix):]
			if rest == "" || strings.Contains(rest, ".") || used[rest] {
				continue
			}
			if p := d.Params[name]; p.T == "object" {
				continue
			}
			extraNames = append(extraNames, name)
		}
		sort.Strings(extraNames)
		for _, name := range extraNames {
			p := d.Params[name]
			rest := name[len(prefix):]
			t := "string"
			if p.T != "" {
				t = kindOf(p.T)
			}
			inst.Extra = append(inst.Extra, ViewField{
				Name: name, Key: rest, Label: rest, Value: p.V, Type: t,
				Writable: writableOf(p, false), Secret: isSecretName(name),
			})
		}
		out = append(out, inst)
	}
	return out
}

// ---------------------------------------------------------------- typing / validation

// typeFor decides the xsd type to send for a parameter: what the device itself
// reported if known, otherwise what the profile says, otherwise string.
func typeFor(d *Device, name string) string {
	if p := d.Params[name]; p != nil && p.T != "" && p.T != "object" {
		return p.T
	}
	for _, g := range groups {
		m := g.Re.FindString(name)
		if m == "" {
			continue
		}
		rest := name[len(m):]
		for _, fd := range g.Fields {
			for _, alt := range strings.Split(fd.Key, "|") {
				if alt == rest {
					return xsdOf(fd.Type)
				}
			}
		}
	}
	return "xsd:string"
}

// normalizeValue validates v for the type and converts booleans to 1/0.
func normalizeValue(typ, v string) (string, error) {
	switch typ {
	case "xsd:boolean":
		switch strings.ToLower(strings.TrimSpace(v)) {
		case "1", "true", "yes", "on":
			return "1", nil
		case "0", "false", "no", "off":
			return "0", nil
		}
		return "", fmt.Errorf("%q is not a boolean (use 1/0 or true/false)", v)
	case "xsd:unsignedInt", "xsd:unsignedLong":
		n, err := strconv.ParseUint(strings.TrimSpace(v), 10, 64)
		if err != nil {
			return "", fmt.Errorf("%q is not an unsigned integer", v)
		}
		return strconv.FormatUint(n, 10), nil
	case "xsd:int", "xsd:long":
		n, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
		if err != nil {
			return "", fmt.Errorf("%q is not an integer", v)
		}
		return strconv.FormatInt(n, 10), nil
	}
	return v, nil
}

// ---------------------------------------------------------------- Wi-Fi security

func wifiSecurityParams(d *Device, prefix, mode, password string) ([]cwmp.ParamValue, error) {
	if is181(d) {
		return wifiSecurity181(d, prefix, mode, password)
	}
	if !groupByKey("wifi").Re.MatchString(prefix) || !strings.HasSuffix(prefix, ".") {
		return nil, fmt.Errorf("%q is not a WLANConfiguration instance", prefix)
	}
	has := func(leaf string) bool { _, ok := d.Params[prefix+leaf]; return ok }
	if !has("BeaconType") {
		return nil, fmt.Errorf("this WLAN instance has no BeaconType parameter")
	}
	var ps []cwmp.ParamValue
	add := func(leaf, val string) {
		if has(leaf) {
			ps = append(ps, cwmp.ParamValue{Name: prefix + leaf, Value: val, Type: "xsd:string"})
		}
	}
	needKey := true
	switch mode {
	case "wpa2":
		add("BeaconType", "11i")
		add("IEEE11iAuthenticationMode", "PSKAuthentication")
		add("IEEE11iEncryptionModes", "AESEncryption")
	case "wpa-wpa2":
		add("BeaconType", "WPAand11i")
		add("WPAAuthenticationMode", "PSKAuthentication")
		add("WPAEncryptionModes", "TKIPandAESEncryption")
		add("IEEE11iAuthenticationMode", "PSKAuthentication")
		add("IEEE11iEncryptionModes", "TKIPandAESEncryption")
	case "wpa":
		add("BeaconType", "WPA")
		add("WPAAuthenticationMode", "PSKAuthentication")
		add("WPAEncryptionModes", "TKIPEncryption")
	case "open":
		needKey = false
		add("BeaconType", "None")
		add("BasicEncryptionModes", "None")
		add("BasicAuthenticationMode", "None")
	default:
		return nil, fmt.Errorf("unknown security mode %q", mode)
	}
	if needKey {
		if err := checkPassphrase(password); err != nil {
			return nil, err
		}
		n := 0
		for _, leaf := range []string{"PreSharedKey.1.KeyPassphrase", "KeyPassphrase"} {
			if has(leaf) {
				add(leaf, password)
				n++
			}
		}
		if n == 0 {
			return nil, fmt.Errorf("this WLAN instance has no passphrase parameter")
		}
	}
	return ps, nil
}

// ---------------------------------------------------------------- WAN profile creation

type ExtraParam struct {
	Leaf  string `json:"leaf"`
	Value string `json:"value"`
	Type  string `json:"type,omitempty"` // string bool uint int (optional hint)
}

type WANCreateReq struct {
	Type       string       `json:"type"`       // dhcp | static | pppoe
	WANDevice  string       `json:"wanDevice"`  // default "1"
	ConnDevice string       `json:"connDevice"` // "new" or an existing WANConnectionDevice number
	Name       string       `json:"name"`
	NAT        *bool        `json:"nat"`
	Enable     *bool        `json:"enable"`
	MTU        int          `json:"mtu"`
	VLAN       int          `json:"vlan"`
	IP         string       `json:"ip"`
	Mask       string       `json:"mask"`
	Gateway    string       `json:"gateway"`
	DNS        string       `json:"dns"`
	Username   string       `json:"username"`
	Password   string       `json:"password"`
	Service    string       `json:"service"`
	AC         string       `json:"ac"`
	Extra      []ExtraParam `json:"extra"`
}

var (
	digitsRe = regexp.MustCompile(`^\d+$`)
	leafRe   = regexp.MustCompile(`^[A-Za-z0-9_\-]+(\.[A-Za-z0-9_\-]+)*$`)
	nameRe   = regexp.MustCompile(`^[A-Za-z0-9_.\- ]{1,64}$`)
)

func boolPtr(p *bool, def bool) bool {
	if p == nil {
		return def
	}
	return *p
}

func validIPList(s string) error {
	for _, part := range strings.Split(s, ",") {
		if net.ParseIP(strings.TrimSpace(part)) == nil {
			return fmt.Errorf("%q is not a valid IP address", strings.TrimSpace(part))
		}
	}
	return nil
}

func guessLeafType(d *Device, leaf string) string {
	for name, p := range d.Params {
		if p.T != "" && p.T != "object" && strings.Contains(name, ".WANConnectionDevice.") && strings.HasSuffix(name, "."+leaf) {
			return p.T
		}
	}
	return "xsd:string"
}

func buildWANCreate(d *Device, r WANCreateReq) ([]Op, error) {
	if r.WANDevice == "" {
		r.WANDevice = "1"
	}
	if r.ConnDevice == "" {
		r.ConnDevice = "new"
	}
	if !digitsRe.MatchString(r.WANDevice) || (r.ConnDevice != "new" && !digitsRe.MatchString(r.ConnDevice)) {
		return nil, fmt.Errorf("wanDevice and connDevice must be numbers (connDevice may also be \"new\")")
	}
	if !nameRe.MatchString(r.Name) {
		return nil, fmt.Errorf("name is required (letters, digits, space . _ -, up to 64 characters)")
	}
	if r.MTU != 0 && (r.MTU < 576 || r.MTU > 9000) {
		return nil, fmt.Errorf("MTU must be between 576 and 9000")
	}
	if r.DNS != "" {
		if err := validIPList(r.DNS); err != nil {
			return nil, fmt.Errorf("dns: %v", err)
		}
	}

	if r.VLAN < 0 || r.VLAN > 4094 {
		return nil, fmt.Errorf("the VLAN ID must be 1 to 4094, or empty")
	}
	switch r.Type {
	case "dhcp":
	case "static":
		if !validIPv4(r.IP) || !validMask(r.Mask) || !validIPv4(r.Gateway) {
			return nil, fmt.Errorf("a static profile needs an IP address, a subnet mask and a gateway, each like 192.168.1.2")
		}
	case "pppoe":
		if r.Username == "" || r.Password == "" {
			return nil, fmt.Errorf("PPPoE needs a username and a password")
		}
	default:
		return nil, fmt.Errorf("type must be dhcp, static or pppoe")
	}
	if is181(d) {
		return buildWANCreate181(d, r)
	}

	var kind string
	var ps []cwmp.ParamValue
	str := func(leaf, v string) { ps = append(ps, cwmp.ParamValue{Name: leaf, Value: v, Type: "xsd:string"}) }
	bl := func(leaf string, v bool) {
		ps = append(ps, cwmp.ParamValue{Name: leaf, Value: map[bool]string{true: "1", false: "0"}[v], Type: "xsd:boolean"})
	}
	num := func(leaf string, v int) {
		ps = append(ps, cwmp.ParamValue{Name: leaf, Value: strconv.Itoa(v), Type: "xsd:unsignedInt"})
	}

	switch r.Type {
	case "dhcp":
		kind = "WANIPConnection."
		str("Name", r.Name)
		str("ConnectionType", "IP_Routed")
		str("AddressingType", "DHCP")
		bl("NATEnabled", boolPtr(r.NAT, true))
		if r.MTU > 0 {
			num("MaxMTUSize", r.MTU)
		}
		if r.DNS != "" {
			bl("DNSEnabled", true)
			bl("DNSOverrideAllowed", true)
			str("DNSServers", r.DNS)
		}
	case "static":
		kind = "WANIPConnection."
		str("Name", r.Name)
		str("ConnectionType", "IP_Routed")
		str("AddressingType", "Static")
		str("ExternalIPAddress", r.IP)
		str("SubnetMask", r.Mask)
		str("DefaultGateway", r.Gateway)
		bl("NATEnabled", boolPtr(r.NAT, true))
		if r.MTU > 0 {
			num("MaxMTUSize", r.MTU)
		}
		if r.DNS != "" {
			bl("DNSEnabled", true)
			str("DNSServers", r.DNS)
		}
	case "pppoe":
		kind = "WANPPPConnection."
		str("Name", r.Name)
		str("ConnectionType", "IP_Routed")
		str("Username", r.Username)
		str("Password", r.Password)
		if r.Service != "" {
			str("PPPoEServiceName", r.Service)
		}
		if r.AC != "" {
			str("PPPoEACName", r.AC)
		}
		bl("NATEnabled", boolPtr(r.NAT, true))
		if r.MTU > 0 {
			num("MaxMRUSize", r.MTU)
		}
		if r.DNS != "" {
			bl("DNSEnabled", true)
			str("DNSServers", r.DNS)
		}
	}

	for _, x := range r.Extra {
		if !leafRe.MatchString(x.Leaf) {
			return nil, fmt.Errorf("extra parameter %q: invalid name", x.Leaf)
		}
		typ := guessLeafType(d, x.Leaf)
		if x.Type != "" {
			typ = xsdOf(x.Type)
		}
		v, err := normalizeValue(typ, x.Value)
		if err != nil {
			return nil, fmt.Errorf("extra parameter %s: %v", x.Leaf, err)
		}
		ps = append(ps, cwmp.ParamValue{Name: x.Leaf, Value: v, Type: typ})
	}
	var devPS []cwmp.ParamValue // settings of the WANConnectionDevice
	if r.VLAN > 0 {
		id, mode := "", ""
		for _, k := range []string{"wanip", "wanppp"} {
			for _, inst := range buildView(d, groupByKey(k)) {
				if id == "" {
					id, mode = vlanOf(d, inst.Path)
				}
			}
		}
		if id == "" {
			return nil, fmt.Errorf("this device does not say over TR-069 how it sets a VLAN. Leave the VLAN empty and set it on the device's own page")
		}
		put := func(name, value, typ string) {
			if c := connRe.FindString(name); c != "" {
				ps = append(ps, cwmp.ParamValue{Name: name[len(c):], Value: value, Type: typ})
			} else {
				devPS = append(devPS, cwmp.ParamValue{Name: name[len(connDevRe.FindString(name)):], Value: value, Type: typ})
			}
		}
		typ := "xsd:unsignedInt"
		if p := d.Params[id]; p != nil && p.T != "" {
			typ = p.T
		}
		put(id, strconv.Itoa(r.VLAN), typ)
		if mode != "" {
			v, t := vlanOn(d, mode)
			put(mode, v, t)
		}
	}
	if len(devPS) > 0 && r.ConnDevice != "new" {
		return nil, fmt.Errorf("on this device a VLAN belongs to a connection of its own: choose \"new\"")
	}
	bl("Enable", boolPtr(r.Enable, true))

	base := fmt.Sprintf("%sWANDevice.%s.WANConnectionDevice.", d.Root, r.WANDevice)
	var ops []Op
	conn := base + r.ConnDevice + "."
	if r.ConnDevice == "new" {
		ops = append(ops, Op{Kind: "add", Path: base, Save: "cd"})
		conn = base + "${cd}."
	}
	if len(devPS) > 0 {
		for i := range devPS {
			devPS[i].Name = conn + devPS[i].Name
		}
		ops = append(ops, Op{Kind: "set", Params: devPS})
	}
	ops = append(ops, Op{Kind: "add", Path: conn + kind, Save: "ci"})
	inst := conn + kind + "${ci}."
	for i := range ps {
		ps[i].Name = inst + ps[i].Name
	}
	// the new instance's leaf names are unknown until the device lists them
	ops = append(ops, Op{Kind: "set", Params: ps}, Op{Kind: "getnames", Path: inst}, Op{Kind: "getprefix", Paths: []string{inst}})
	return ops, nil
}

type WANOptions struct {
	WANDevices  []string            `json:"wanDevices"`
	ConnDevices map[string][]string `json:"connDevices"`
}

var wanDevRe = regexp.MustCompile(`^InternetGatewayDevice\.WANDevice\.(\d+)\.(?:WANConnectionDevice\.(\d+)\.)?`)

func wanOptions(d *Device) WANOptions {
	wd := map[string]bool{}
	cd := map[string]map[string]bool{}
	for name := range d.Params {
		m := wanDevRe.FindStringSubmatch(name)
		if m == nil {
			continue
		}
		wd[m[1]] = true
		if m[2] != "" {
			if cd[m[1]] == nil {
				cd[m[1]] = map[string]bool{}
			}
			cd[m[1]][m[2]] = true
		}
	}
	keys := func(m map[string]bool) []string {
		var out []string
		for k := range m {
			out = append(out, k)
		}
		sort.Slice(out, func(i, j int) bool { return naturalLess(out[i], out[j]) })
		return out
	}
	o := WANOptions{WANDevices: keys(wd), ConnDevices: map[string][]string{}}
	if o.WANDevices == nil {
		o.WANDevices = []string{}
	}
	for k, v := range cd {
		o.ConnDevices[k] = keys(v)
	}
	return o
}
