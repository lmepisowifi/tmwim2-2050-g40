// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

// Package cpesim is a CPE (device) simulator used to test the ACS end to end.
// Its data model is TR-098, or TR-181 with Model181
// found in the AP-1 SDK (Wi-Fi, Ethernet ports, WAN IP/PPP connections,
// vendor VLAN leaves), and it is deliberately strict like real firmware:
// types are enforced, read-only parameters fault, sets are atomic.
package cpesim

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"tr069acs/internal/cwmp"
)

type Config struct {
	ACSURL, ACSUser, ACSPass string
	CRListen                 string // "127.0.0.1:0" picks a free port
	CRUser, CRPass           string
	Manufacturer, OUI        string
	ProductClass, Serial     string
	NoCookies                bool // behave like a CPE that drops the session cookie
	RefuseFullTree           bool // fault GetParameterNames(root, NextLevel=false)
	NS                       string
	Model181                 bool   // the newer data model
	VLANBelowDevice          bool   // TR-098: the VLAN is in the WANConnectionDevice, as with many GPON brands
	DropAfterSet             bool   // answers a "set" and is gone (its network restarts)
	First                    string // sent as the first message after the Inform
	RefuseAdd                string // no new entry in the table that ends like this
}

type param struct {
	v, t string // t: string boolean unsignedInt int
	w    bool
}

type Sim struct {
	cfg Config

	mu       sync.Mutex
	tree     map[string]*param
	objs     map[string]bool // object path -> instances may be added/deleted
	boots    int
	Sets     int
	sessions int
	pending  []string // events for the next Inform

	crSrv   *http.Server
	crURL   string
	trigger chan struct{}
	stop    chan struct{}
}

func New(cfg Config) *Sim {
	if cfg.NS == "" {
		cfg.NS = cwmp.DefaultNS
	}
	if cfg.Manufacturer == "" {
		cfg.Manufacturer = "Example"
	}
	if cfg.OUI == "" {
		cfg.OUI = "00E04C"
	}
	if cfg.ProductClass == "" {
		cfg.ProductClass = "AP-1"
	}
	if cfg.Serial == "" {
		cfg.Serial = "SIM000001"
	}
	s := &Sim{cfg: cfg, trigger: make(chan struct{}, 4), stop: make(chan struct{})}
	s.seed()
	s.pending = []string{"0 BOOTSTRAP", "1 BOOT"}
	return s
}

const R = "InternetGatewayDevice."

func (s *Sim) put(name, v, t string, w bool) {
	s.tree[name] = &param{v: v, t: t, w: w}
	for i := 0; i < len(name); i++ { // register every parent object
		if name[i] == '.' {
			if _, ok := s.objs[name[:i+1]]; !ok {
				s.objs[name[:i+1]] = false
			}
		}
	}
}

type leaf struct {
	n, v, t string
	w       bool
}

func (s *Sim) putAll(prefix string, ls []leaf) {
	for _, l := range ls {
		s.put(prefix+l.n, l.v, l.t, l.w)
	}
}

func wlan(i int, ssid string, ch int) []leaf {
	return []leaf{
		{"Enable", "1", "boolean", true}, {"Status", "Up", "string", false}, {"Name", fmt.Sprintf("wlan%d", i-1), "string", false},
		{"BSSID", fmt.Sprintf("02:11:22:33:44:%02x", i), "string", false}, {"Channel", strconv.Itoa(ch), "unsignedInt", true},
		{"AutoChannelEnable", "0", "boolean", true}, {"SSID", ssid, "string", true}, {"BeaconType", "11i", "string", true},
		{"Standard", "n", "string", true}, {"KeyPassphrase", "", "string", true},
		{"BasicEncryptionModes", "None", "string", true}, {"BasicAuthenticationMode", "None", "string", true},
		{"WPAEncryptionModes", "TKIPandAESEncryption", "string", true}, {"WPAAuthenticationMode", "PSKAuthentication", "string", true},
		{"IEEE11iEncryptionModes", "AESEncryption", "string", true}, {"IEEE11iAuthenticationMode", "PSKAuthentication", "string", true},
		{"SSIDAdvertisementEnabled", "1", "boolean", true}, {"RadioEnabled", "1", "boolean", true},
		{"TransmitPower", "100", "unsignedInt", true}, {"WMMEnable", "1", "boolean", true},
		{"RegulatoryDomain", "US", "string", true}, {"PossibleChannels", "1-11", "string", false},
		{"TotalAssociations", "0", "unsignedInt", false},
		{"PreSharedKey.1.KeyPassphrase", "", "string", true},
		{"Stats.BytesSent", "0", "unsignedInt", false},
		{"X_Quirk_Unreadable", "x", "string", false}, // reading this faults the whole request
	}
}

var ethLeaves = func(i int) []leaf {
	return []leaf{
		{"Enable", "1", "boolean", true}, {"Status", "NoLink", "string", false}, {"Name", fmt.Sprintf("eth0.%d", i+1), "string", false},
		{"MACAddress", fmt.Sprintf("02:aa:bb:cc:dd:%02x", i), "string", false}, {"MaxBitRate", "Auto", "string", true},
		{"DuplexMode", "Auto", "string", true}, {"MACAddressControlEnabled", "0", "boolean", true},
	}
}

func ipConnLeaves(name string) []leaf {
	return []leaf{
		{"Enable", "1", "boolean", true}, {"Name", name, "string", true}, {"ConnectionType", "IP_Routed", "string", true},
		{"AddressingType", "DHCP", "string", true}, {"NATEnabled", "1", "boolean", true}, {"ExternalIPAddress", "0.0.0.0", "string", true},
		{"SubnetMask", "0.0.0.0", "string", true}, {"DefaultGateway", "0.0.0.0", "string", true}, {"DNSEnabled", "1", "boolean", true},
		{"DNSServers", "", "string", true}, {"MaxMTUSize", "1500", "unsignedInt", true}, {"ConnectionStatus", "Disconnected", "string", false},
		{"X_CT-COM_VLANMode", "0", "unsignedInt", true}, {"X_CT-COM_VLANIDMark", "0", "unsignedInt", true},
		{"X_CT-COM_ServiceList", "INTERNET", "string", true},
	}
}

func pppConnLeaves(name string) []leaf {
	return []leaf{
		{"Enable", "1", "boolean", true}, {"Name", name, "string", true}, {"ConnectionType", "IP_Routed", "string", true},
		{"Username", "", "string", true}, {"Password", "", "string", true}, {"PPPoEServiceName", "", "string", true},
		{"PPPoEACName", "", "string", true}, {"NATEnabled", "1", "boolean", true}, {"MaxMRUSize", "1492", "unsignedInt", true},
		{"DNSEnabled", "1", "boolean", true}, {"DNSServers", "", "string", true}, {"ConnectionStatus", "Disconnected", "string", false},
		{"ExternalIPAddress", "0.0.0.0", "string", false},
		{"X_CT-COM_VLANMode", "0", "unsignedInt", true}, {"X_CT-COM_VLANIDMark", "0", "unsignedInt", true},
	}
}

// root is the first word of every name
func (s *Sim) root() string {
	if s.cfg.Model181 {
		return "Device."
	}
	return R
}

func (s *Sim) mgmt(leaf string) *param { return s.tree[s.root()+"ManagementServer."+leaf] }

func (s *Sim) table(names ...string) {
	for _, n := range names {
		s.objs[n] = true
	}
}

var leaves181 = map[string][]leaf{
	"Ethernet.VLANTermination.": {{"Enable", "0", "boolean", true}, {"LowerLayers", "", "string", true}, {"VLANID", "0", "unsignedInt", true}},
	"PPP.Interface.": {{"Enable", "0", "boolean", true}, {"LowerLayers", "", "string", true}, {"Username", "", "string", true}, {"Password", "", "string", true},
		{"ConnectionStatus", "Disconnected", "string", false}, {"LastConnectionError", "ERROR_NONE", "string", false}, {"MaxMRUSize", "1492", "unsignedInt", true}, {"PPPoE.ServiceName", "", "string", true}},
	"IP.Interface.":         {{"Enable", "0", "boolean", true}, {"Alias", "", "string", true}, {"LowerLayers", "", "string", true}, {"Status", "Down", "string", false}, {"MaxMTUSize", "1500", "unsignedInt", true}},
	"IPv4Address.":          {{"Enable", "0", "boolean", true}, {"IPAddress", "", "string", true}, {"SubnetMask", "", "string", true}, {"AddressingType", "Static", "string", false}},
	"DHCPv4.Client.":        {{"Enable", "0", "boolean", true}, {"Interface", "", "string", true}, {"Status", "Disabled", "string", false}},
	"NAT.InterfaceSetting.": {{"Enable", "0", "boolean", true}, {"Interface", "", "string", true}},
	"IPv4Forwarding.":       {{"Enable", "0", "boolean", true}, {"DestIPAddress", "", "string", true}, {"GatewayIPAddress", "", "string", true}, {"Interface", "", "string", true}},
	"DNS.Client.Server.":    {{"Enable", "0", "boolean", true}, {"DNSServer", "", "string", true}, {"Interface", "", "string", true}},
}

func (s *Sim) set(name, v string) { s.tree[name].v = v }

func (s *Sim) seed181() {
	d := "Device."
	for i, r := range []struct{ band, ch, ssid string }{{"2.4GHz", "6", "Sim181-2G"}, {"5GHz", "36", "Sim181-5G"}} {
		n := strconv.Itoa(i + 1)
		s.putAll(d+"WiFi.Radio."+n+".", []leaf{{"Enable", "1", "boolean", true}, {"Channel", r.ch, "unsignedInt", true}, {"AutoChannelEnable", "0", "boolean", true},
			{"OperatingFrequencyBand", r.band, "string", true}, {"OperatingChannelBandwidth", "Auto", "string", true}, {"TransmitPower", "100", "int", true}, {"PossibleChannels", "1-13", "string", false}})
		s.putAll(d+"WiFi.SSID."+n+".", []leaf{{"Enable", "1", "boolean", true}, {"SSID", r.ssid, "string", true}, {"Status", "Up", "string", false}, {"BSSID", "02:00:00:00:00:0" + n, "string", false},
			{"LowerLayers", d + "WiFi.Radio." + n, "string", true}})
		s.putAll(d+"WiFi.AccessPoint."+strconv.Itoa(2-i)+".", []leaf{{"Enable", "1", "boolean", true}, {"SSIDReference", d + "WiFi.SSID." + n, "string", true}, {"SSIDAdvertisementEnabled", "1", "boolean", true},
			{"AssociatedDeviceNumberOfEntries", "3", "unsignedInt", false}, {"Security.ModesSupported", "None,WPA2-Personal,WPA3-Personal,WPA3-Personal-Transition", "string", false},
			{"Security.ModeEnabled", "WPA2-Personal", "string", true}, {"Security.KeyPassphrase", "", "string", true}, {"X_Quirk_Unreadable", "x", "string", false}})
	}
	s.putAll(d+"WiFi.SSID.3.", []leaf{{"Enable", "0", "boolean", true}, {"SSID", "uplink", "string", true}, {"LowerLayers", d + "WiFi.Radio.1", "string", true}})
	for i := 1; i <= 3; i++ {
		up := "0"
		if i == 1 {
			up = "1"
		}
		s.putAll(fmt.Sprintf(d+"Ethernet.Interface.%d.", i), []leaf{{"Enable", "1", "boolean", true}, {"Status", "Down", "string", false}, {"Name", fmt.Sprintf("eth%d", i-1), "string", false},
			{"MACAddress", fmt.Sprintf("02:00:00:00:01:%02x", i), "string", false}, {"MaxBitRate", "-1", "int", true}, {"DuplexMode", "Auto", "string", true}, {"Upstream", up, "boolean", false}})
	}
	s.putAll(d+"Ethernet.Link.1.", []leaf{{"Enable", "1", "boolean", true}, {"LowerLayers", d + "Ethernet.Interface.1", "string", true}})
	s.putAll(d+"Bridging.Bridge.1.Port.1.", []leaf{{"Enable", "1", "boolean", true}, {"LowerLayers", d + "Ethernet.Interface.2", "string", true}})
	s.table(d+"Ethernet.VLANTermination.", d+"PPP.Interface.", d+"IP.Interface.", d+"DHCPv4.Client.", d+"NAT.InterfaceSetting.", d+"Routing.Router.1.IPv4Forwarding.", d+"DNS.Client.Server.")
	for _, o := range []string{"Ethernet.", "PPP.", "IP.", "DHCPv4.", "NAT.", "Routing.", "Routing.Router.", "Routing.Router.1.", "DNS.", "DNS.Client."} {
		s.objs[d+o] = false
	}
	s.addObject(d + "IP.Interface.") // 1: the home network, on the bridge
	s.set(d+"IP.Interface.1.LowerLayers", d+"Bridging.Bridge.1.Port.1")
	s.set(d+"IP.Interface.1.Enable", "1")
	s.addObject(d + "IP.Interface.") // 2: the internet, by DHCP
	s.set(d+"IP.Interface.2.LowerLayers", d+"Ethernet.Link.1")
	s.set(d+"IP.Interface.2.Alias", "internet")
	s.set(d+"IP.Interface.2.Enable", "1")
	s.addObject(d + "IP.Interface.2.IPv4Address.")
	s.set(d+"IP.Interface.2.IPv4Address.1.IPAddress", "192.0.2.7")
	s.tree[d+"IP.Interface.2.IPv4Address.1.AddressingType"].v = "DHCP"
	for _, t := range []string{"DHCPv4.Client.", "NAT.InterfaceSetting."} {
		s.addObject(d + t)
		s.set(d+t+"1.Interface", d+"IP.Interface.2")
		s.set(d+t+"1.Enable", "1")
	}
}

func (s *Sim) seed() {
	s.tree, s.objs = map[string]*param{}, map[string]bool{}
	R := s.root()
	s.putAll(R+"DeviceInfo.", []leaf{
		{"Manufacturer", s.cfg.Manufacturer, "string", false}, {"ManufacturerOUI", s.cfg.OUI, "string", false},
		{"ProductClass", s.cfg.ProductClass, "string", false}, {"SerialNumber", s.cfg.Serial, "string", false},
		{"HardwareVersion", "V1.0", "string", false}, {"SoftwareVersion", "1.0.0-sim", "string", false}, {"UpTime", "100", "unsignedInt", false},
	})
	s.putAll(R+"ManagementServer.", []leaf{
		{"URL", s.cfg.ACSURL, "string", true}, {"Username", s.cfg.ACSUser, "string", true}, {"Password", s.cfg.ACSPass, "string", true},
		{"PeriodicInformEnable", "0", "boolean", true}, {"PeriodicInformInterval", "3600", "unsignedInt", true},
		{"ParameterKey", "", "string", false}, {"ConnectionRequestURL", "", "string", false},
		{"ConnectionRequestUsername", "", "string", true}, {"ConnectionRequestPassword", "", "string", true},
		{"STUNEnable", "0", "boolean", true},
	})
	if s.cfg.Model181 {
		s.seed181()
		s.updateCRURL()
		return
	}
	s.putAll(R+"LANDevice.1.WLANConfiguration.1.", wlan(1, "SimNet-2G", 6))
	s.putAll(R+"LANDevice.1.WLANConfiguration.2.", wlan(2, "SimNet-5G", 36))
	for i := 1; i <= 4; i++ {
		s.putAll(fmt.Sprintf(R+"LANDevice.1.LANEthernetInterfaceConfig.%d.", i), ethLeaves(i))
	}
	s.putAll(R+"WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.", ipConnLeaves("internet"))
	s.put(R+"WANDevice.1.WANConnectionDevice.1.WANPPPConnection.", "", "", false)
	delete(s.tree, R+"WANDevice.1.WANConnectionDevice.1.WANPPPConnection.")
	s.objs[R+"WANDevice.1.WANConnectionDevice.1.WANPPPConnection."] = true
	s.objs[R+"WANDevice.1.WANConnectionDevice.1.WANIPConnection."] = true
	s.objs[R+"WANDevice.1.WANConnectionDevice."] = true
	for _, inst := range []string{R + "WANDevice.1.WANConnectionDevice.1.WANIPConnection.1."} {
		s.objs[inst] = false
	}
	if s.cfg.VLANBelowDevice {
		s.moveVLAN(R + "WANDevice.1.WANConnectionDevice.1.")
	}
	s.updateCRURL()
}

// moveVLAN: the connection has no VLAN of its own, the WANConnectionDevice has one
func (s *Sim) moveVLAN(dev string) {
	for n := range s.tree {
		if strings.HasPrefix(n, dev) && strings.Contains(n, "X_CT-COM_VLAN") {
			delete(s.tree, n)
		}
	}
	link := dev + "X_CT-COM_WANGponLinkConfig."
	if s.tree[link+"Mode"] == nil {
		s.putAll(link, []leaf{{"Enable", "1", "boolean", true}, {"Mode", "0", "unsignedInt", true}, {"VLANIDMark", "0", "unsignedInt", true}})
	}
}

func (s *Sim) updateCRURL() {
	if p := s.mgmt("ConnectionRequestURL"); p != nil {
		p.v = s.crURL
	}
}

// ---- inspection helpers for tests ----

func (s *Sim) Get(name string) (string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if p := s.tree[name]; p != nil {
		return p.v, true
	}
	return "", false
}

func (s *Sim) HasObject(path string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, ok := s.objs[path]
	return ok
}

func (s *Sim) Names() int         { s.mu.Lock(); defer s.mu.Unlock(); return len(s.tree) + len(s.objs) }
func (s *Sim) Boots() int         { s.mu.Lock(); defer s.mu.Unlock(); return s.boots }
func (s *Sim) Sessions() int      { s.mu.Lock(); defer s.mu.Unlock(); return s.sessions }
func (s *Sim) ParamCount() int    { s.mu.Lock(); defer s.mu.Unlock(); return len(s.tree) }
func (s *Sim) CRURL() string      { return s.crURL }
func (s *Sim) DeviceSlug() string { return s.cfg.OUI + "-" + s.cfg.ProductClass + "-" + s.cfg.Serial }

// ---- lifecycle ----

// Start opens the connection-request listener and the background loop that
// runs a session whenever the ACS pokes the device.
func (s *Sim) Start() error {
	addr := s.cfg.CRListen
	if addr == "" {
		addr = "127.0.0.1:0"
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return err
	}
	s.crURL = "http://" + ln.Addr().String() + "/cr"
	s.mu.Lock()
	s.updateCRURL()
	s.mu.Unlock()
	auth := cwmp.NewAuthenticator("cpe", s.cfg.CRUser, s.cfg.CRPass, "digest")
	s.crSrv = &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// like real firmware, honour the login configured via ManagementServer
		// parameters once the ACS has provisioned one
		s.mu.Lock()
		auth.User, auth.Pass = s.cfg.CRUser, s.cfg.CRPass
		if u := s.mgmt("ConnectionRequestUsername"); u != nil && u.v != "" {
			auth.User = u.v
			if p := s.mgmt("ConnectionRequestPassword"); p != nil {
				auth.Pass = p.v
			}
		}
		ok, stale := auth.Check(r)
		if !ok {
			auth.Challenge(w, stale)
			s.mu.Unlock()
			return
		}
		s.mu.Unlock()
		select {
		case s.trigger <- struct{}{}:
		default:
		}
		w.WriteHeader(http.StatusOK)
	})}
	go func() { _ = s.crSrv.Serve(ln) }()
	go func() {
		for {
			select {
			case <-s.trigger:
				s.mu.Lock()
				s.pending = append(s.pending, "6 CONNECTION REQUEST")
				s.mu.Unlock()
				_ = s.Session()
			case <-s.stop:
				return
			}
		}
	}()
	return nil
}

func (s *Sim) Close() {
	close(s.stop)
	if s.crSrv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_ = s.crSrv.Shutdown(ctx)
	}
}

// ---- CWMP client session ----

func (s *Sim) informParams() []cwmp.ParamValue {
	R := s.root()
	names := []string{
		R + "DeviceInfo.HardwareVersion", R + "DeviceInfo.SoftwareVersion", R + "DeviceInfo.ProductClass",
		R + "ManagementServer.ConnectionRequestURL", R + "ManagementServer.ParameterKey",
		R + "WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.ExternalIPAddress",
	}
	var out []cwmp.ParamValue
	for _, n := range names {
		if p := s.tree[n]; p != nil {
			out = append(out, cwmp.ParamValue{Name: n, Value: p.v, Type: "xsd:" + p.t})
		}
	}
	return out
}

// Session performs one full CWMP session: Inform, then answer ACS RPCs until
// the ACS has nothing more to send.
func (s *Sim) Session() error {
	s.mu.Lock()
	events := s.pending
	s.pending = nil
	s.sessions++
	did := cwmp.DeviceID{Manufacturer: s.cfg.Manufacturer, OUI: s.cfg.OUI, ProductClass: s.cfg.ProductClass, SerialNumber: s.cfg.Serial}
	inform := cwmp.BuildEnvelope(s.cfg.NS, "inform-1", cwmp.InformBody(did, events, s.informParams(), 0))
	s.mu.Unlock()

	hc := &http.Client{Timeout: 30 * time.Second}
	if !s.cfg.NoCookies {
		jar, _ := cookiejar.New(nil)
		hc.Jar = jar
	}
	ca := &cwmp.ClientAuth{User: s.cfg.ACSUser, Pass: s.cfg.ACSPass}
	post := func(body []byte) ([]byte, int, error) {
		resp, err := ca.Do(hc, http.MethodPost, s.cfg.ACSURL, body, map[string]string{"Content-Type": "text/xml; charset=utf-8", "SOAPAction": ""})
		if err != nil {
			return nil, 0, err
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(resp.Body)
		return data, resp.StatusCode, err
	}

	data, code, err := post(inform)
	if err != nil {
		return err
	}
	if code != 200 {
		return fmt.Errorf("Inform got HTTP %d", code)
	}
	if env, err := cwmp.ParseEnvelope(data); err != nil || env.Method != "InformResponse" {
		return fmt.Errorf("expected InformResponse, got %q (%v)", string(data), err)
	} else if env.NS != s.cfg.NS {
		return fmt.Errorf("ACS echoed namespace %q, expected %q", env.NS, s.cfg.NS)
	}

	rebooted, factory := false, false
	last := ""
	out := []byte(nil) // empty POST: "I have nothing to send"
	s.mu.Lock()
	if s.cfg.First != "" {
		out = cwmp.BuildEnvelope(s.cfg.NS, "first", s.cfg.First)
		s.cfg.First = ""
	}
	s.mu.Unlock()
	for i := 0; i < 5000; i++ {
		data, code, err = post(out)
		if err != nil {
			return err
		}
		if s.cfg.DropAfterSet && last == "SetParameterValues" {
			return nil
		}
		if code == http.StatusNoContent || len(strings.TrimSpace(string(data))) == 0 {
			break
		}
		if code != 200 {
			return fmt.Errorf("ACS answered HTTP %d", code)
		}
		env, err := cwmp.ParseEnvelope(data)
		if err != nil {
			return fmt.Errorf("unparseable ACS message: %v", err)
		}
		switch env.Method {
		case "Reboot":
			rebooted = true
		case "FactoryReset":
			factory = true
		}
		s.mu.Lock()
		body := s.handle(env)
		s.mu.Unlock()
		if env.Method == "SetParameterValues" {
			s.Sets++
		}
		last = env.Method
		if last == "TransferCompleteResponse" {
			out = nil
			continue
		}
		out = cwmp.BuildEnvelope(s.cfg.NS, env.ID, body)
	}
	if rebooted || factory {
		s.mu.Lock()
		s.boots++
		if factory {
			s.seed()
			s.pending = []string{"0 BOOTSTRAP", "1 BOOT"}
		} else {
			s.pending = []string{"1 BOOT", "M Reboot"}
		}
		s.mu.Unlock()
		go func() { time.Sleep(200 * time.Millisecond); _ = s.Session() }() // the device comes back and informs
	}
	return nil
}

// ---- RPC handling (called with s.mu held) ----

func b2s(b bool) string {
	if b {
		return "1"
	}
	return "0"
}

func (s *Sim) handle(env *cwmp.Envelope) string {
	switch env.Method {
	case "GetParameterNames":
		return s.getNames(env.Body.ChildText("ParameterPath"), env.Body.ChildText("NextLevel") == "1")
	case "GetParameterValues":
		var names []string
		if pn := env.Body.Child("ParameterNames"); pn != nil {
			for _, x := range pn.Children("string") {
				names = append(names, strings.TrimSpace(x.Text))
			}
		}
		return s.getValues(names)
	case "SetParameterValues":
		return s.setValues(env.Body)
	case "AddObject":
		return s.addObject(env.Body.ChildText("ObjectName"))
	case "DeleteObject":
		return s.delObject(env.Body.ChildText("ObjectName"))
	case "Reboot":
		return `<cwmp:RebootResponse/>`
	case "FactoryReset":
		return `<cwmp:FactoryResetResponse/>`
	case "Download":
		return `<cwmp:DownloadResponse><Status>1</Status><StartTime>0001-01-01T00:00:00Z</StartTime><CompleteTime>0001-01-01T00:00:00Z</CompleteTime></cwmp:DownloadResponse>`
	}
	return cwmp.FaultBody("9000", "Method not supported")
}

func (s *Sim) allNames() []string {
	var names []string
	for n := range s.tree {
		names = append(names, n)
	}
	for o := range s.objs {
		names = append(names, o)
	}
	sort.Strings(names)
	return names
}

func (s *Sim) getNames(path string, next bool) string {
	R := s.root()
	if path == "" {
		path = R
	}
	if s.cfg.RefuseFullTree && !next && path == R {
		return cwmp.FaultBody("9003", "Invalid arguments: request too large")
	}
	if _, isObj := s.objs[path]; !isObj {
		if _, isLeaf := s.tree[path]; !isLeaf {
			return cwmp.FaultBody("9005", "Invalid parameter name")
		}
	}
	var infos []string
	for _, n := range s.allNames() {
		if !strings.HasPrefix(n, path) {
			continue
		}
		if next {
			rest := n[len(path):]
			if rest == "" {
				continue
			}
			if i := strings.Index(rest, "."); i >= 0 && i != len(rest)-1 {
				continue
			}
		}
		w := false
		if p := s.tree[n]; p != nil {
			w = p.w
		} else {
			w = s.objs[n]
		}
		infos = append(infos, `<ParameterInfoStruct><Name>`+cwmp.Esc(n)+`</Name><Writable>`+b2s(w)+`</Writable></ParameterInfoStruct>`)
	}
	return fmt.Sprintf(`<cwmp:GetParameterNamesResponse><ParameterList soap-enc:arrayType="cwmp:ParameterInfoStruct[%d]">%s</ParameterList></cwmp:GetParameterNamesResponse>`,
		len(infos), strings.Join(infos, ""))
}

func (s *Sim) getValues(names []string) string {
	var out []string
	add := func(n string, p *param) {
		out = append(out, `<ParameterValueStruct><Name>`+cwmp.Esc(n)+`</Name><Value xsi:type="xsd:`+p.t+`">`+cwmp.Esc(p.v)+`</Value></ParameterValueStruct>`)
	}
	for _, n := range names {
		if strings.HasSuffix(n, "X_Quirk_Unreadable") {
			return cwmp.FaultBody("9002", "Internal error")
		}
		if p := s.tree[n]; p != nil {
			add(n, p)
			continue
		}
		if _, ok := s.objs[n]; ok && strings.HasSuffix(n, ".") {
			for _, m := range s.allNames() {
				if strings.HasPrefix(m, n) && s.tree[m] != nil {
					add(m, s.tree[m])
				}
			}
			continue
		}
		return cwmp.FaultBody("9005", "Invalid parameter name: "+n)
	}
	return fmt.Sprintf(`<cwmp:GetParameterValuesResponse><ParameterList soap-enc:arrayType="cwmp:ParameterValueStruct[%d]">%s</ParameterList></cwmp:GetParameterValuesResponse>`,
		len(out), strings.Join(out, ""))
}

var enums = map[string][]string{
	"BeaconType":     {"None", "Basic", "WPA", "11i", "WPAand11i"},
	"AddressingType": {"DHCP", "Static"},
	"ConnectionType": {"IP_Routed", "IP_Bridged", "PPPoE_Bridged", "Unconfigured"},
	"MaxBitRate":     {"Auto", "-1", "10", "100", "1000"},
	"DuplexMode":     {"Auto", "Half", "Full"},
}

func validate(name string, p *param, typ, v string) (code, msg string) {
	if !p.w {
		return "9008", "Attempt to set a non-writable parameter"
	}
	if strings.TrimPrefix(typ, "xsd:") != p.t {
		return "9006", fmt.Sprintf("Invalid parameter type (expected xsd:%s, got %s)", p.t, typ)
	}
	leaf := name[strings.LastIndex(name, ".")+1:]
	switch p.t {
	case "boolean":
		if v != "0" && v != "1" && v != "true" && v != "false" {
			return "9007", "Invalid parameter value"
		}
	case "unsignedInt":
		n, err := strconv.ParseUint(v, 10, 32)
		if err != nil {
			return "9007", "Invalid parameter value"
		}
		if leaf == "Channel" && n > 196 || leaf == "TransmitPower" && n > 100 || leaf == "X_CT-COM_VLANIDMark" && n > 4094 {
			return "9007", "Value out of range"
		}
	}
	if e, ok := enums[leaf]; ok {
		found := false
		for _, x := range e {
			found = found || x == v
		}
		if !found {
			return "9007", "Invalid parameter value (not in enumeration)"
		}
	}
	if leaf == "KeyPassphrase" && len(v) != 0 && (len(v) < 8 || len(v) > 63) && len(v) != 64 {
		return "9007", "Passphrase must be 8-63 characters"
	}
	return "", ""
}

func (s *Sim) setValues(body *cwmp.Node) string {
	type item struct{ name, typ, val string }
	var items []item
	if pl := body.Child("ParameterList"); pl != nil {
		for _, st := range pl.Children("ParameterValueStruct") {
			v := st.Child("Value")
			it := item{name: st.ChildText("Name")}
			if v != nil {
				it.val, it.typ = v.Text, v.Attr["type"]
			}
			items = append(items, it)
		}
	}
	var faults []cwmp.SetFault
	for _, it := range items {
		p := s.tree[it.name]
		if p == nil {
			faults = append(faults, cwmp.SetFault{Name: it.name, Code: "9005", Msg: "Invalid parameter name"})
			continue
		}
		if c, m := validate(it.name, p, it.typ, it.val); c != "" {
			faults = append(faults, cwmp.SetFault{Name: it.name, Code: c, Msg: m})
		}
	}
	if len(faults) > 0 { // atomic: nothing is applied
		return cwmp.FaultBodyWithSets("9003", "Invalid arguments", faults)
	}
	for _, it := range items {
		s.tree[it.name].v = it.val
	}
	return `<cwmp:SetParameterValuesResponse><Status>0</Status></cwmp:SetParameterValuesResponse>`
}

func (s *Sim) addObject(path string) string {
	if s.cfg.RefuseAdd != "" && s.sessions > 0 && strings.HasSuffix(path, s.cfg.RefuseAdd) {
		return cwmp.FaultBody("9004", "Resources exceeded")
	}
	if !s.objs[path] || !strings.HasSuffix(path, ".") {
		return cwmp.FaultBody("9005", "Invalid parameter name (not a multi-instance object)")
	}
	max := 0
	for o := range s.objs {
		if strings.HasPrefix(o, path) && len(o) > len(path) {
			rest := strings.TrimSuffix(o[len(path):], ".")
			if n, err := strconv.Atoi(strings.SplitN(rest, ".", 2)[0]); err == nil && n > max {
				max = n
			}
		}
	}
	inst := fmt.Sprintf("%s%d.", path, max+1)
	s.objs[inst] = false
	switch {
	case strings.HasSuffix(path, "WANConnectionDevice."):
		s.objs[inst+"WANIPConnection."] = true
		s.objs[inst+"WANPPPConnection."] = true
	case strings.HasSuffix(path, "WANIPConnection."):
		s.objs[inst] = true
		s.putAll(inst, ipConnLeaves(""))
	case strings.HasSuffix(path, "WANPPPConnection."):
		s.objs[inst] = true
		s.putAll(inst, pppConnLeaves(""))
	}
	for t, ls := range leaves181 {
		if s.cfg.Model181 && strings.HasSuffix(path, t) {
			s.objs[inst] = true
			s.putAll(inst, ls)
			if t == "IP.Interface." {
				s.objs[inst+"IPv4Address."] = true
			}
		}
	}
	if i := strings.Index(inst, "WANConnectionDevice."); s.cfg.VLANBelowDevice && i > 0 {
		n, _, _ := strings.Cut(inst[i+len("WANConnectionDevice."):], ".")
		s.moveVLAN(inst[:i] + "WANConnectionDevice." + n + ".")
	}
	return fmt.Sprintf(`<cwmp:AddObjectResponse><InstanceNumber>%d</InstanceNumber><Status>0</Status></cwmp:AddObjectResponse>`, max+1)
}

func (s *Sim) delObject(path string) string {
	w, ok := s.objs[path]
	if !ok || !w {
		return cwmp.FaultBody("9005", "Invalid parameter name (not a deletable object instance)")
	}
	for n := range s.tree {
		if strings.HasPrefix(n, path) {
			delete(s.tree, n)
		}
	}
	for o := range s.objs {
		if strings.HasPrefix(o, path) {
			delete(s.objs, o)
		}
	}
	return `<cwmp:DeleteObjectResponse><Status>0</Status></cwmp:DeleteObjectResponse>`
}

func (s *Sim) First(b string)       { s.mu.Lock(); s.cfg.First = b; s.mu.Unlock() }
func (s *Sim) Drop(b bool)          { s.cfg.DropAfterSet = b }
func (s *Sim) Quiet(name, v string) { s.mu.Lock(); s.tree[name].v = v; s.mu.Unlock() }
func (s *Sim) QuietDel(p string)    { s.mu.Lock(); s.delObject(p); s.mu.Unlock() }
func (s *Sim) QuietReset() {
	s.mu.Lock()
	s.seed()
	s.pending = []string{"0 BOOTSTRAP", "1 BOOT"}
	s.mu.Unlock()
}
