// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package cwmp

import (
	"bytes"
	"encoding/xml"
	"errors"
	"fmt"
	"strconv"
	"strings"
)

const (
	NSSoapEnv = "http://schemas.xmlsoap.org/soap/envelope/"
	NSSoapEnc = "http://schemas.xmlsoap.org/soap/encoding/"
	NSXsd     = "http://www.w3.org/2001/XMLSchema"
	NSXsi     = "http://www.w3.org/2001/XMLSchema-instance"
	// DefaultNS is used when a device did not tell us which CWMP version it speaks.
	DefaultNS = "urn:dslforum-org:cwmp-1-0"
)

type DeviceID struct {
	Manufacturer string
	OUI          string
	ProductClass string
	SerialNumber string
}

// ParamValue is a parameter name/value with its xsd type (e.g. "xsd:string").
type ParamValue struct {
	Name  string `json:"name"`
	Value string `json:"value"`
	Type  string `json:"type,omitempty"`
}

type ParamInfo struct {
	Name     string
	Writable bool
}

type Inform struct {
	DeviceID    DeviceID
	Events      []string
	CurrentTime string
	RetryCount  string
	Params      []ParamValue
}

type SetFault struct {
	Name string
	Code string
	Msg  string
}

type Fault struct {
	Code string
	Msg  string
	Sets []SetFault
}

func (f *Fault) String() string {
	s := fmt.Sprintf("fault %s: %s", f.Code, f.Msg)
	for _, sf := range f.Sets {
		s += fmt.Sprintf(" [%s: %s %s]", sf.Name, sf.Code, sf.Msg)
	}
	return s
}

// Envelope is a parsed SOAP message: the cwmp:ID header, the namespace of the
// first body element (the CWMP version) and that element's local name.
type Envelope struct {
	ID     string
	NS     string
	Method string
	Body   *Node // the method element
}

func ParseEnvelope(data []byte) (*Envelope, error) {
	root, err := ParseXML(data)
	if err != nil {
		return nil, err
	}
	if root.Name != "Envelope" {
		return nil, errors.New("not a SOAP envelope")
	}
	env := &Envelope{}
	if h := root.Child("Header"); h != nil {
		env.ID = h.ChildText("ID")
	}
	body := root.Child("Body")
	if body == nil || len(body.Kids) == 0 {
		return nil, errors.New("SOAP body is empty")
	}
	m := body.Kids[0]
	env.Method, env.NS, env.Body = m.Name, m.Space, m
	return env, nil
}

// Fault returns the decoded fault when the body is a SOAP Fault, else nil.
func (e *Envelope) Fault() *Fault {
	if e.Method != "Fault" {
		return nil
	}
	f := &Fault{}
	if d := e.Body.Child("detail"); d != nil {
		if c := d.Child("Fault"); c != nil {
			f.Code, f.Msg = c.ChildText("FaultCode"), c.ChildText("FaultString")
			for _, s := range c.Children("SetParameterValuesFault") {
				f.Sets = append(f.Sets, SetFault{
					Name: s.ChildText("ParameterName"),
					Code: s.ChildText("FaultCode"),
					Msg:  s.ChildText("FaultString"),
				})
			}
		}
	}
	if f.Code == "" {
		f.Code = e.Body.ChildText("faultcode")
	}
	if f.Msg == "" {
		f.Msg = e.Body.ChildText("faultstring")
	}
	return f
}

func parseParamValues(pl *Node) []ParamValue {
	if pl == nil {
		return nil
	}
	var out []ParamValue
	for _, s := range pl.Children("ParameterValueStruct") {
		pv := ParamValue{Name: s.ChildText("Name")}
		if v := s.Child("Value"); v != nil {
			pv.Value = v.Text
			pv.Type = v.Attr["type"]
		}
		if pv.Name != "" {
			out = append(out, pv)
		}
	}
	return out
}

func ParseInform(n *Node) *Inform {
	inf := &Inform{}
	if d := n.Child("DeviceId"); d != nil {
		inf.DeviceID = DeviceID{
			Manufacturer: d.ChildText("Manufacturer"),
			OUI:          d.ChildText("OUI"),
			ProductClass: d.ChildText("ProductClass"),
			SerialNumber: d.ChildText("SerialNumber"),
		}
	}
	if ev := n.Child("Event"); ev != nil {
		for _, e := range ev.Children("EventStruct") {
			if c := e.ChildText("EventCode"); c != "" {
				inf.Events = append(inf.Events, c)
			}
		}
	}
	inf.CurrentTime = n.ChildText("CurrentTime")
	inf.RetryCount = n.ChildText("RetryCount")
	inf.Params = parseParamValues(n.Child("ParameterList"))
	return inf
}

func ParseGetParameterNamesResponse(n *Node) []ParamInfo {
	var out []ParamInfo
	pl := n.Child("ParameterList")
	if pl == nil {
		return nil
	}
	for _, s := range pl.Children("ParameterInfoStruct") {
		w := strings.ToLower(s.ChildText("Writable"))
		out = append(out, ParamInfo{Name: s.ChildText("Name"), Writable: w == "1" || w == "true"})
	}
	return out
}

func ParseGetParameterValuesResponse(n *Node) []ParamValue {
	return parseParamValues(n.Child("ParameterList"))
}

func ParseStatus(n *Node) int {
	v, _ := strconv.Atoi(n.ChildText("Status"))
	return v
}

func ParseAddObjectResponse(n *Node) (instance string, status int) {
	return n.ChildText("InstanceNumber"), ParseStatus(n)
}

// ---- building messages ----

// Esc escapes text for use in XML character data.
func Esc(s string) string {
	var b bytes.Buffer
	_ = xml.EscapeText(&b, []byte(s))
	return b.String()
}

// NormType maps whatever prefix:type a device used to the xsd: prefix this
// package declares on its envelopes.
func NormType(t string) string {
	if i := strings.LastIndex(t, ":"); i >= 0 {
		t = t[i+1:]
	}
	switch t {
	case "string", "boolean", "int", "unsignedInt", "long", "unsignedLong", "dateTime", "base64", "hexBinary":
		return "xsd:" + t
	}
	return "xsd:string"
}

// BuildEnvelope wraps a body fragment in a SOAP envelope. ns is the CWMP
// namespace URI and must be the one the device used in its Inform.
func BuildEnvelope(ns, id, body string) []byte {
	if ns == "" {
		ns = DefaultNS
	}
	var b strings.Builder
	b.WriteString(`<?xml version="1.0" encoding="UTF-8"?>`)
	b.WriteString(`<soap-env:Envelope xmlns:soap-env="` + NSSoapEnv + `" xmlns:soap-enc="` + NSSoapEnc +
		`" xmlns:xsd="` + NSXsd + `" xmlns:xsi="` + NSXsi + `" xmlns:cwmp="` + Esc(ns) + `">`)
	b.WriteString(`<soap-env:Header><cwmp:ID soap-env:mustUnderstand="1">` + Esc(id) + `</cwmp:ID></soap-env:Header>`)
	b.WriteString(`<soap-env:Body>` + body + `</soap-env:Body></soap-env:Envelope>`)
	return []byte(b.String())
}

func b01(v bool) string {
	if v {
		return "1"
	}
	return "0"
}

func InformResponseBody() string {
	return `<cwmp:InformResponse><MaxEnvelopes>1</MaxEnvelopes></cwmp:InformResponse>`
}

func TransferCompleteResponseBody() string {
	return `<cwmp:TransferCompleteResponse/>`
}

func GetRPCMethodsResponseBody(methods []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, `<cwmp:GetRPCMethodsResponse><MethodList soap-enc:arrayType="xsd:string[%d]">`, len(methods))
	for _, m := range methods {
		b.WriteString("<string>" + Esc(m) + "</string>")
	}
	b.WriteString(`</MethodList></cwmp:GetRPCMethodsResponse>`)
	return b.String()
}

func GetParameterNamesBody(path string, nextLevel bool) string {
	return `<cwmp:GetParameterNames><ParameterPath>` + Esc(path) + `</ParameterPath><NextLevel>` + b01(nextLevel) + `</NextLevel></cwmp:GetParameterNames>`
}

func GetParameterValuesBody(names []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, `<cwmp:GetParameterValues><ParameterNames soap-enc:arrayType="xsd:string[%d]">`, len(names))
	for _, n := range names {
		b.WriteString("<string>" + Esc(n) + "</string>")
	}
	b.WriteString(`</ParameterNames></cwmp:GetParameterValues>`)
	return b.String()
}

func SetParameterValuesBody(ps []ParamValue, key string) string {
	var b strings.Builder
	fmt.Fprintf(&b, `<cwmp:SetParameterValues><ParameterList soap-enc:arrayType="cwmp:ParameterValueStruct[%d]">`, len(ps))
	for _, p := range ps {
		b.WriteString(`<ParameterValueStruct><Name>` + Esc(p.Name) + `</Name><Value xsi:type="` + NormType(p.Type) + `">` + Esc(p.Value) + `</Value></ParameterValueStruct>`)
	}
	b.WriteString(`</ParameterList><ParameterKey>` + Esc(key) + `</ParameterKey></cwmp:SetParameterValues>`)
	return b.String()
}

func AddObjectBody(path, key string) string {
	return `<cwmp:AddObject><ObjectName>` + Esc(path) + `</ObjectName><ParameterKey>` + Esc(key) + `</ParameterKey></cwmp:AddObject>`
}

func DeleteObjectBody(path, key string) string {
	return `<cwmp:DeleteObject><ObjectName>` + Esc(path) + `</ObjectName><ParameterKey>` + Esc(key) + `</ParameterKey></cwmp:DeleteObject>`
}

func RebootBody(key string) string {
	return `<cwmp:Reboot><CommandKey>` + Esc(key) + `</CommandKey></cwmp:Reboot>`
}

func FactoryResetBody() string {
	return `<cwmp:FactoryReset/>`
}

func DownloadBody(key, fileType, url, user, pass string, size int, target string) string {
	return `<cwmp:Download><CommandKey>` + Esc(key) + `</CommandKey><FileType>` + Esc(fileType) + `</FileType><URL>` + Esc(url) +
		`</URL><Username>` + Esc(user) + `</Username><Password>` + Esc(pass) + `</Password><FileSize>` + strconv.Itoa(size) +
		`</FileSize><TargetFileName>` + Esc(target) + `</TargetFileName><DelaySeconds>0</DelaySeconds><SuccessURL></SuccessURL><FailureURL></FailureURL></cwmp:Download>`
}

// FaultBody builds a SOAP fault carrying a CWMP fault struct.
func FaultBody(code, msg string) string {
	return `<soap-env:Fault><faultcode>Client</faultcode><faultstring>CWMP fault</faultstring><detail><cwmp:Fault><FaultCode>` +
		Esc(code) + `</FaultCode><FaultString>` + Esc(msg) + `</FaultString></cwmp:Fault></detail></soap-env:Fault>`
}

// ---- CPE-side builders (used by the simulator) ----

func InformBody(d DeviceID, events []string, ps []ParamValue, retry int) string {
	var b strings.Builder
	b.WriteString(`<cwmp:Inform><DeviceId><Manufacturer>` + Esc(d.Manufacturer) + `</Manufacturer><OUI>` + Esc(d.OUI) +
		`</OUI><ProductClass>` + Esc(d.ProductClass) + `</ProductClass><SerialNumber>` + Esc(d.SerialNumber) + `</SerialNumber></DeviceId>`)
	fmt.Fprintf(&b, `<Event soap-enc:arrayType="cwmp:EventStruct[%d]">`, len(events))
	for _, e := range events {
		b.WriteString(`<EventStruct><EventCode>` + Esc(e) + `</EventCode><CommandKey></CommandKey></EventStruct>`)
	}
	b.WriteString(`</Event><MaxEnvelopes>1</MaxEnvelopes><CurrentTime>2026-01-01T00:00:00+00:00</CurrentTime>`)
	fmt.Fprintf(&b, `<RetryCount>%d</RetryCount>`, retry)
	fmt.Fprintf(&b, `<ParameterList soap-enc:arrayType="cwmp:ParameterValueStruct[%d]">`, len(ps))
	for _, p := range ps {
		b.WriteString(`<ParameterValueStruct><Name>` + Esc(p.Name) + `</Name><Value xsi:type="` + NormType(p.Type) + `">` + Esc(p.Value) + `</Value></ParameterValueStruct>`)
	}
	b.WriteString(`</ParameterList></cwmp:Inform>`)
	return b.String()
}

// FaultBodyWithSets builds a SOAP fault whose detail lists per-parameter
// SetParameterValues faults (used by the simulator).
func FaultBodyWithSets(code, msg string, sets []SetFault) string {
	var b strings.Builder
	b.WriteString(`<soap-env:Fault><faultcode>Client</faultcode><faultstring>CWMP fault</faultstring><detail><cwmp:Fault><FaultCode>` +
		Esc(code) + `</FaultCode><FaultString>` + Esc(msg) + `</FaultString>`)
	for _, s := range sets {
		b.WriteString(`<SetParameterValuesFault><ParameterName>` + Esc(s.Name) + `</ParameterName><FaultCode>` + Esc(s.Code) +
			`</FaultCode><FaultString>` + Esc(s.Msg) + `</FaultString></SetParameterValuesFault>`)
	}
	b.WriteString(`</cwmp:Fault></detail></soap-env:Fault>`)
	return b.String()
}
