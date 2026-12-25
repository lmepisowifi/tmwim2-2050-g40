// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"tr069acs/internal/cwmp"
)

// ---------------------------------------------------------------- raw XML log

type LogEntry struct {
	T    int64  `json:"t"`
	Dev  string `json:"dev"`
	Dir  string `json:"dir"`
	Body string `json:"body"`
}

// XMLLog keeps the most recent raw SOAP messages in memory (and optionally in
// a file). It is the quickest way to debug vendor quirks.
type XMLLog struct {
	mu   sync.Mutex
	buf  []LogEntry
	max  int
	file *os.File
}

func NewXMLLog(max int, path string) *XMLLog {
	l := &XMLLog{max: max}
	if path != "" {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			log.Printf("xml log file: %v", err)
		} else {
			l.file = f
		}
	}
	return l
}

func (l *XMLLog) Add(dev, dir string, body []byte) {
	if l == nil || l.max <= 0 {
		return
	}
	b := body
	if len(b) > 256<<10 {
		b = append(append([]byte{}, b[:256<<10]...), []byte("\n...[truncated]")...)
	}
	e := LogEntry{T: time.Now().Unix(), Dev: dev, Dir: dir, Body: string(b)}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buf = append(l.buf, e)
	if len(l.buf) > l.max {
		l.buf = l.buf[len(l.buf)-l.max:]
	}
	if l.file != nil {
		fmt.Fprintf(l.file, "---- %s %s %s\n%s\n", time.Unix(e.T, 0).Format(time.RFC3339), dev, dir, e.Body)
	}
}

func (l *XMLLog) List(dev string, limit int) []LogEntry {
	l.mu.Lock()
	defer l.mu.Unlock()
	var out []LogEntry
	for i := len(l.buf) - 1; i >= 0 && len(out) < limit; i-- {
		if dev == "" || l.buf[i].Dev == dev {
			out = append(out, l.buf[i])
		}
	}
	return out
}

// ---------------------------------------------------------------- sessions

type sentOp struct {
	Kind   string
	Names  []string
	Path   string
	Params []cwmp.ParamValue
	Next   bool
	Save   string
}

// Session is one CWMP conversation with one device (one Inform to the final
// empty reply). All fields are guarded by mu.
type Session struct {
	mu       sync.Mutex
	ID       string
	DeviceID string
	NS       string
	IP       string
	Last     time.Time
	TaskID   int64
	seq      int
	sent     *sentOp
	strikes  int // consecutive empty POSTs while an RPC was outstanding

	// transient state of the operation currently executing
	opIdx     int
	bulk      [][]string
	bulkInit  bool
	crawling  bool
	crawlQ    []string
	crawlSeen map[string]bool
	names     map[string]bool // all that the running "getnames" has brought
	gotNames  int
	gotValues int
	skipped   int
}

func (s *Session) resetOp(idx int) {
	s.opIdx = idx
	s.bulk, s.bulkInit = nil, false
	s.crawling, s.crawlQ, s.crawlSeen = false, nil, nil
	s.names = nil
	s.gotNames, s.gotValues, s.skipped = 0, 0, 0
}

type Engine struct {
	cfg  *Config
	st   *Store
	auth *cwmp.Authenticator
	log  *XMLLog

	mu       sync.Mutex
	sessions map[string]*Session
	big      sync.Mutex
}

const maxMessage = 4 << 20

func NewEngine(cfg *Config, st *Store, auth *cwmp.Authenticator, xl *XMLLog) *Engine {
	return &Engine{cfg: cfg, st: st, auth: auth, log: xl, sessions: map[string]*Session{}}
}

func remoteHost(r *http.Request) string {
	h, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return h
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

func (e *Engine) cookieSession(r *http.Request) *Session {
	c, err := r.Cookie("acsid")
	if err != nil {
		return nil
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.sessions[c.Value]
}

// ipSession is the fallback for CPEs that do not return the session cookie:
// if exactly one live session exists from that address, it is the one.
func (e *Engine) ipSession(r *http.Request) *Session {
	host := remoteHost(r)
	e.mu.Lock()
	defer e.mu.Unlock()
	var found *Session
	for _, s := range e.sessions {
		if s.IP == host {
			if found != nil {
				return nil
			}
			found = s
		}
	}
	return found
}

func (e *Engine) endSession(s *Session) {
	e.mu.Lock()
	delete(e.sessions, s.ID)
	e.mu.Unlock()
}

// RunJanitor drops sessions whose device went silent and re-queues their task.
func (e *Engine) RunJanitor(stop <-chan struct{}) {
	t := time.NewTicker(15 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			e.mu.Lock()
			var stale []*Session
			for _, s := range e.sessions {
				if time.Since(s.Last) > e.cfg.SessionTimeout {
					stale = append(stale, s)
				}
			}
			e.mu.Unlock()
			for _, s := range stale {
				if s.mu.TryLock() {
					e.abort(s, "timed out")
					e.endSession(s)
					s.mu.Unlock()
				}
			}
		case <-stop:
			return
		}
	}
}

func nonIdempotentBefore(t *Task, idx int) bool {
	for i := 0; i < idx && i < len(t.Ops); i++ {
		switch t.Ops[i].Kind {
		case "add", "del", "reboot", "factoryreset", "download":
			return true
		}
	}
	return false
}

// onlyReadingLeft: everything that changes something was accepted, and only the look at the result is missing
func onlyReadingLeft(t *Task) bool {
	changed := false
	for i, o := range t.Ops {
		reads := strings.HasPrefix(o.Kind, "get")
		if i >= t.Idx && !reads {
			return false
		}
		changed = changed || i < t.Idx && !reads
	}
	return changed
}

// transferDone takes the report about a file (firmware) that a device was told to load. It comes minutes later, often after a restart.
func (e *Engine) transferDone(dev string, n *cwmp.Node) {
	var id int64
	if _, err := fmt.Sscanf(n.ChildText("CommandKey"), "acs-task-%d", &id); err != nil {
		return
	}
	code, text := "0", ""
	if f := n.Child("FaultStruct"); f != nil {
		code, text = strings.TrimSpace(f.ChildText("FaultCode")), f.ChildText("FaultString")
	}
	e.st.UpdateTask(dev, id, func(d *Device, t *Task) {
		if code == "" || code == "0" {
			t.Results = append(t.Results, OpResult{Kind: "download", Status: "ok", Detail: "the device has loaded the file"})
			return
		}
		t.State, t.Error = "failed", strings.TrimSpace(code+": "+text)
		log.Printf("acs: %s could not load the file of task %d: %s", dev, id, t.Error)
	})
}

// prune removes the names that a complete list of the device does not have any more: a WAN profile deleted on its own page, for example
func (e *Engine) prune(s *Session, path string) {
	seen := s.names
	s.names = nil
	e.st.Update(s.DeviceID, func(d *Device) {
		// a list that is much shorter than before is more likely a device that does not tell all
		if path != d.Root || s.skipped > 0 || len(seen)*2 < len(d.Params) {
			return
		}
		for n := range d.Params {
			if !seen[n] && n != d.Root {
				delete(d.Params, n)
			}
		}
	})
}

// abort is called when a session ends with its task unfinished.
func (e *Engine) abort(s *Session, why string) {
	if s.TaskID == 0 {
		return
	}
	id := s.TaskID
	e.st.UpdateTask(s.DeviceID, id, func(d *Device, t *Task) {
		if t.State != "running" {
			return
		}
		switch {
		case onlyReadingLeft(t): // a new name or a WAN profile restarts the network of many devices, so they leave before it is read again
			t.State = "done"
		case nonIdempotentBefore(t, t.Idx):
			t.State, t.Error = "failed", "session ended mid-way ("+why+"); not retried automatically because earlier steps already changed the device"
		case t.Attempts >= 3:
			t.State, t.Error = "failed", "session ended before the task finished ("+why+") three times"
		default:
			t.State, t.Idx, t.Vars = "pending", 0, nil
		}
	})
	e.undo(s.DeviceID, id)
	s.TaskID, s.sent = 0, nil
}

// ---------------------------------------------------------------- HTTP handler

func (e *Engine) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet, http.MethodHead:
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprintln(w, "TR-069 ACS")
		return
	case http.MethodPost:
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	// the password first: nobody else may fill the router's memory
	sess := e.cookieSession(r)
	if sess == nil {
		if ok, stale := e.auth.Check(r); !ok {
			_, _ = io.CopyN(io.Discard, r.Body, 64<<10)
			e.auth.Challenge(w, stale)
			return
		}
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, maxMessage+1))
	if err != nil {
		http.Error(w, "read error", http.StatusBadRequest)
		return
	}
	if len(body) > maxMessage {
		log.Printf("acs: message from %s is too big", remoteHost(r))
		http.Error(w, "too big", http.StatusRequestEntityTooLarge)
		return
	}
	// one message at a time is taken apart: the names of all settings of a device are the biggest one, some megabytes
	e.big.Lock()
	defer e.big.Unlock()

	if len(bytes.TrimSpace(body)) == 0 { // the CPE has nothing (more) to say: our turn
		if sess == nil {
			sess = e.ipSession(r)
		}
		if sess == nil {
			e.emptyReply(w)
			return
		}
		sess.mu.Lock()
		defer sess.mu.Unlock()
		sess.Last = time.Now()
		if sess.sent != nil { // the device ignored our last request
			sess.strikes++
			if sess.strikes >= 3 {
				log.Printf("acs: %s ignored an RPC three times, closing the session", sess.DeviceID)
				e.abort(sess, "device did not answer the request")
				e.endSession(sess)
				e.emptyReply(w)
				return
			}
		} else {
			sess.strikes = 0
		}
		e.reply(w, sess)
		return
	}

	env, err := cwmp.ParseEnvelope(body)
	if err != nil {
		log.Printf("acs: bad envelope from %s: %v", remoteHost(r), err)
		http.Error(w, "bad SOAP envelope", http.StatusBadRequest)
		return
	}
	if env.Method == "Inform" {
		e.handleInform(w, r, env, body)
		return
	}
	if sess == nil {
		sess = e.ipSession(r)
	}
	if sess == nil {
		e.emptyReply(w)
		return
	}
	sess.mu.Lock()
	defer sess.mu.Unlock()
	sess.Last = time.Now()
	sess.strikes = 0
	e.log.Add(sess.DeviceID, "CPE->ACS", body)

	switch {
	case env.Method == "TransferComplete":
		e.transferDone(sess.DeviceID, env.Body)
		e.writeEnvelope(w, sess, env.ID, cwmp.TransferCompleteResponseBody())
	case env.Method == "GetRPCMethods":
		e.writeEnvelope(w, sess, env.ID, cwmp.GetRPCMethodsResponseBody([]string{"GetRPCMethods", "Inform", "TransferComplete"}))
	case env.Method == "Fault":
		e.onFault(sess, env.Fault())
		e.reply(w, sess)
	case strings.HasSuffix(env.Method, "Response"):
		e.onResponse(sess, env)
		e.reply(w, sess)
	default: // CPE-initiated RPC we do not implement (Kicked, RequestDownload, ...)
		e.writeEnvelope(w, sess, env.ID, cwmp.FaultBody("8000", "method not supported: "+env.Method))
	}
}

// sendXML writes a SOAP message with an explicit Content-Length: some older
// gSOAP-based CPE stacks do not cope with chunked transfer encoding.
func sendXML(w http.ResponseWriter, out []byte) {
	w.Header().Set("Content-Type", "text/xml; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(len(out)))
	_, _ = w.Write(out)
}

// emptyReply ends the conversation: HTTP 204 (or an empty 200 with -empty-reply-200).
func (e *Engine) emptyReply(w http.ResponseWriter) {
	if e.cfg.EmptyReply200 {
		w.Header().Set("Content-Length", "0")
		w.WriteHeader(http.StatusOK)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (e *Engine) writeEnvelope(w http.ResponseWriter, s *Session, id, body string) {
	out := cwmp.BuildEnvelope(s.NS, id, body)
	e.log.Add(s.DeviceID, "ACS->CPE", out)
	sendXML(w, out)
}

func (e *Engine) reply(w http.ResponseWriter, s *Session) {
	out := e.next(s)
	if out == nil {
		e.endSession(s)
		e.emptyReply(w)
		return
	}
	e.log.Add(s.DeviceID, "ACS->CPE", out)
	sendXML(w, out)
}

func (e *Engine) handleInform(w http.ResponseWriter, r *http.Request, env *cwmp.Envelope, raw []byte) {
	inf := cwmp.ParseInform(env.Body)
	id := deviceIDFrom(inf.DeviceID)
	if id == "" {
		http.Error(w, "Inform without DeviceId", http.StatusBadRequest)
		return
	}
	e.log.Add(id, "CPE->ACS", raw)
	now := time.Now().Unix()
	ip := remoteHost(r)
	bootstrap := contains(inf.Events, "0 BOOTSTRAP")

	known := e.st.UpsertDevice(id, func(d *Device, created bool) {
		d.Manufacturer, d.OUI, d.ProductClass, d.Serial = inf.DeviceID.Manufacturer, inf.DeviceID.OUI, inf.DeviceID.ProductClass, inf.DeviceID.SerialNumber
		d.NS, d.IP, d.LastInform, d.LastEvents, d.seen = env.NS, ip, now, inf.Events, time.Now()
		for _, p := range inf.Params {
			d.setParam(p.Name, p.Value, p.Type, now)
			switch {
			case strings.HasPrefix(p.Name, "InternetGatewayDevice."):
				d.Root = "InternetGatewayDevice."
			case strings.HasPrefix(p.Name, "Device."):
				d.Root = "Device."
			}
			switch {
			case strings.HasSuffix(p.Name, ".DeviceInfo.SoftwareVersion"):
				d.SoftwareVersion = p.Value
			case strings.HasSuffix(p.Name, ".DeviceInfo.HardwareVersion"):
				d.HardwareVersion = p.Value
			case strings.HasSuffix(p.Name, ".ManagementServer.ConnectionRequestURL"):
				d.ConnReqURL = strings.TrimSpace(p.Value)
			}
		}
	})
	if !known {
		log.Printf("acs: %s not taken, there are %d devices already", id, maxDevices)
		http.Error(w, "too many devices", http.StatusServiceUnavailable)
		return
	}
	log.Printf("acs: Inform from %s (%s) events=%v params=%d", id, ip, inf.Events, len(inf.Params))

	need := false
	if bootstrap { // new, or everything was erased: the login that it had is gone too
		e.st.Update(id, func(d *Device) {
			if d.Discovered || d.Provisioned || d.CRPass != "" { // (after a restart of this program only the login is known)
				d.CRUser, d.CRPass, d.Provisioned, d.Discovered = "", "", false, false
				now := map[string]*Param{} // the old passwords and WAN profiles do not exist any more either
				for _, p := range inf.Params {
					now[p.Name] = d.Params[p.Name]
				}
				d.Params = now
			}
		})
	}
	e.st.View(id, func(d *Device) { need = !d.Discovered })
	if need && !e.st.HasOpenTask(id, "discover") {
		e.queueDiscovery(id)
	}

	s := &Session{ID: cwmp.RandHex(16), DeviceID: id, NS: env.NS, IP: ip, Last: time.Now(), opIdx: -1}
	e.mu.Lock()
	var old []*Session
	for sid, o := range e.sessions {
		if o.DeviceID == id {
			old = append(old, o)
			delete(e.sessions, sid)
		}
	}
	e.sessions[s.ID] = s
	e.mu.Unlock()
	for _, o := range old {
		o.mu.Lock()
		e.abort(o, "device started a new session")
		o.mu.Unlock()
	}

	http.SetCookie(w, &http.Cookie{Name: "acsid", Value: s.ID, Path: "/", HttpOnly: true})
	out := cwmp.BuildEnvelope(env.NS, env.ID, cwmp.InformResponseBody())
	e.log.Add(id, "ACS->CPE", out)
	sendXML(w, out)
}

func (e *Engine) queueDiscovery(id string) {
	root := "InternetGatewayDevice."
	e.st.View(id, func(d *Device) { root = d.Root })
	_, _ = e.st.AddTask(id, "Discover parameter tree", []Op{
		{Kind: "getnames", Path: root},
		{Kind: "getall"},
	}, "discover")
}

// ---------------------------------------------------------------- task engine

var varRe = regexp.MustCompile(`\$\{([A-Za-z0-9_]+)\}`)

func subst(s string, vars map[string]string) (string, error) {
	missing := ""
	out := varRe.ReplaceAllStringFunc(s, func(m string) string {
		v, ok := vars[m[2:len(m)-1]]
		if !ok {
			missing = m
			return m
		}
		return v
	})
	if missing != "" {
		return "", fmt.Errorf("variable %s is not set (an earlier step failed?)", missing)
	}
	return out, nil
}

var noisy = []string{".Stats.", "Diagnostic", "AssociatedDevice.", "TraceRoute", "NSLookup"}

// bulkChunks lists the readable leaf parameters (optionally only those under
// the given prefixes) in chunks small enough for old CPE firmware.
func (e *Engine) bulkChunks(devID string, prefixes []string) [][]string {
	var names []string
	e.st.View(devID, func(d *Device) {
		for n := range d.Params {
			if strings.HasSuffix(n, ".") {
				continue
			}
			if len(prefixes) > 0 {
				match := false
				for _, p := range prefixes {
					if strings.HasPrefix(n, p) {
						match = true
						break
					}
				}
				if !match {
					continue
				}
			}
			skip := false
			for _, x := range noisy {
				if strings.Contains(n, x) {
					skip = true
					break
				}
			}
			if !skip {
				names = append(names, n)
			}
		}
	})
	sort.Strings(names)
	const size = 80
	var chunks [][]string
	for i := 0; i < len(names); i += size {
		j := i + size
		if j > len(names) {
			j = len(names)
		}
		chunks = append(chunks, names[i:j])
	}
	return chunks
}

// next returns the next RPC for this session, or nil when there is nothing
// left to do (the caller then ends the session with an empty reply).
func (e *Engine) next(s *Session) []byte {
	for guard := 0; guard < 100000; guard++ {
		if s.TaskID == 0 {
			t := e.st.StartNext(s.DeviceID)
			if t == nil {
				return nil
			}
			s.TaskID, s.opIdx, s.sent = t.ID, -1, nil
		}
		task := e.st.TaskCopy(s.DeviceID, s.TaskID)
		if task == nil || task.State != "running" { // cancelled or deleted meanwhile
			s.TaskID, s.sent = 0, nil
			continue
		}
		if task.Idx >= len(task.Ops) {
			e.finish(s, "done", "")
			continue
		}
		if s.opIdx != task.Idx {
			s.resetOp(task.Idx)
		}
		op := task.Ops[task.Idx]
		body, sent, err := e.buildOp(s, task, op)
		if err != nil {
			e.recordResult(s, op.Kind, "fault", err.Error())
			e.finish(s, "failed", err.Error())
			continue
		}
		if sent == nil {
			if op.Kind == "getnames" && !op.NextLevel {
				e.prune(s, op.Path)
			}
			e.advance(s, "ok", e.summary(s, op))
			continue
		}
		s.seq++
		s.sent = sent
		return cwmp.BuildEnvelope(s.NS, fmt.Sprintf("acs-%d", s.seq), body)
	}
	return nil
}

func (e *Engine) summary(s *Session, op Op) string {
	switch op.Kind {
	case "getnames":
		return fmt.Sprintf("%d names", s.gotNames)
	case "getall", "getprefix":
		if s.skipped > 0 {
			return fmt.Sprintf("%d values, %d unreadable skipped", s.gotValues, s.skipped)
		}
		return fmt.Sprintf("%d values", s.gotValues)
	}
	return "nothing to do"
}

func (e *Engine) buildOp(s *Session, t *Task, op Op) (string, *sentOp, error) {
	key := fmt.Sprintf("acs-task-%d", t.ID)
	sub := func(v string) (string, error) { return subst(v, t.Vars) }
	switch op.Kind {
	case "getnames":
		if s.crawling {
			for len(s.crawlQ) > 0 {
				p := s.crawlQ[0]
				s.crawlQ = s.crawlQ[1:]
				if s.crawlSeen[p] {
					continue
				}
				s.crawlSeen[p] = true
				return cwmp.GetParameterNamesBody(p, true), &sentOp{Kind: "getnames", Path: p, Next: true}, nil
			}
			return "", nil, nil
		}
		p, err := sub(op.Path)
		if err != nil {
			return "", nil, err
		}
		return cwmp.GetParameterNamesBody(p, op.NextLevel), &sentOp{Kind: "getnames", Path: p, Next: op.NextLevel}, nil
	case "get":
		var names []string
		for _, n := range op.Paths {
			v, err := sub(n)
			if err != nil {
				return "", nil, err
			}
			names = append(names, v)
		}
		if len(names) == 0 {
			return "", nil, nil
		}
		return cwmp.GetParameterValuesBody(names), &sentOp{Kind: "get", Names: names}, nil
	case "getall", "getprefix":
		if !s.bulkInit {
			s.bulkInit = true
			var prefixes []string
			for _, p := range op.Paths {
				v, err := sub(p)
				if err != nil {
					return "", nil, err
				}
				prefixes = append(prefixes, v)
			}
			if op.Kind == "getprefix" && len(prefixes) == 0 {
				return "", nil, nil
			}
			s.bulk = e.bulkChunks(s.DeviceID, prefixes)
		}
		if len(s.bulk) == 0 {
			return "", nil, nil
		}
		chunk := s.bulk[0]
		s.bulk = s.bulk[1:]
		return cwmp.GetParameterValuesBody(chunk), &sentOp{Kind: "getall", Names: chunk}, nil
	case "set":
		if len(op.Params) == 0 {
			return "", nil, nil
		}
		ps := make([]cwmp.ParamValue, len(op.Params))
		for i, p := range op.Params {
			n, err := sub(p.Name)
			if err != nil {
				return "", nil, err
			}
			ps[i] = cwmp.ParamValue{Name: n, Value: p.Value, Type: p.Type}
		}
		for _, i := range op.Refs {
			v, err := sub(ps[i].Value)
			if err != nil {
				return "", nil, err
			}
			ps[i].Value = v
		}
		return cwmp.SetParameterValuesBody(ps, key), &sentOp{Kind: "set", Params: ps}, nil
	case "add":
		p, err := sub(op.Path)
		if err != nil {
			return "", nil, err
		}
		return cwmp.AddObjectBody(p, key), &sentOp{Kind: "add", Path: p, Save: op.Save}, nil
	case "del":
		p, err := sub(op.Path)
		if err != nil {
			return "", nil, err
		}
		return cwmp.DeleteObjectBody(p, key), &sentOp{Kind: "del", Path: p}, nil
	case "reboot":
		return cwmp.RebootBody(key), &sentOp{Kind: "reboot"}, nil
	case "factoryreset":
		return cwmp.FactoryResetBody(), &sentOp{Kind: "factoryreset"}, nil
	case "download":
		ft := op.FileType
		if ft == "" {
			ft = "1 Firmware Upgrade Image"
		}
		return cwmp.DownloadBody(key, ft, op.URL, op.User, op.Pass, 0, op.Target), &sentOp{Kind: "download"}, nil
	}
	return "", nil, fmt.Errorf("unknown operation %q", op.Kind)
}

func (e *Engine) recordResult(s *Session, kind, status, detail string) {
	e.st.UpdateTask(s.DeviceID, s.TaskID, func(d *Device, t *Task) {
		t.Results = append(t.Results, OpResult{Kind: kind, Status: status, Detail: detail})
	})
}

func (e *Engine) advance(s *Session, status, detail string) {
	kind := ""
	e.st.UpdateTask(s.DeviceID, s.TaskID, func(d *Device, t *Task) {
		if t.Idx < len(t.Ops) {
			kind = t.Ops[t.Idx].Kind
		}
		t.Results = append(t.Results, OpResult{Kind: kind, Status: status, Detail: detail})
		t.Idx++
	})
	s.sent = nil
}

// undo removes the entries that a failed task had added, the last one first
func (e *Engine) undo(dev string, id int64) {
	var ops []Op
	e.st.UpdateTask(dev, id, func(d *Device, t *Task) {
		if t.State != "failed" {
			return
		}
		for i := len(t.Made) - 1; i >= 0; i-- {
			ops = append(ops, Op{Kind: "del", Path: t.Made[i]})
		}
		t.Made = nil
	})
	if ops != nil {
		_, _ = e.st.AddTask(dev, "Remove the unfinished WAN profile", ops, "")
	}
}

// provision runs once for a new device: it gets a login of its own for "report now", and reports every 5 minutes. Without that a change would
// wait until the device reports by itself, with many brands once a day.
func (e *Engine) provision(id string) {
	if !e.cfg.Provision {
		return
	}
	var ps []cwmp.ParamValue
	cr := &CRCreds{User: "acs", Pass: cwmp.RandHex(8)}
	e.st.View(id, func(d *Device) {
		if !d.Discovered || d.CRPass != "" || d.Provisioned {
			return
		}
		for _, p := range []cwmp.ParamValue{{Name: "PeriodicInformEnable", Value: "1", Type: "xsd:boolean"}, {Name: "PeriodicInformInterval", Value: "300", Type: "xsd:unsignedInt"},
			{Name: "ConnectionRequestUsername", Value: cr.User, Type: "xsd:string"}, {Name: "ConnectionRequestPassword", Value: cr.Pass, Type: "xsd:string"}} {
			p.Name = d.Root + "ManagementServer." + p.Name
			if q := d.Params[p.Name]; q != nil && q.W != 2 {
				ps = append(ps, p)
			}
		}
	})
	if ps == nil {
		return
	}
	e.st.Update(id, func(d *Device) { d.Provisioned = true })
	_, _ = e.st.AddTaskMod(id, "First set-up: report every 5 minutes, and when called", []Op{{Kind: "set", Params: ps}}, "", func(t *Task) { t.SetCR = cr })
}

func (e *Engine) finish(s *Session, state, errMsg string) {
	e.st.UpdateTask(s.DeviceID, s.TaskID, func(d *Device, t *Task) {
		t.State, t.Error = state, errMsg
		if state == "done" && t.OnDone == "discover" {
			d.Discovered = true
		}
		if state == "done" && t.SetCR != nil {
			d.CRUser, d.CRPass = t.SetCR.User, t.SetCR.Pass
		}
	})
	e.undo(s.DeviceID, s.TaskID)
	e.provision(s.DeviceID)
	if state == "failed" {
		log.Printf("acs: task %d on %s failed: %s", s.TaskID, s.DeviceID, errMsg)
	}
	s.TaskID, s.sent = 0, nil
}

var wantResponse = map[string]string{
	"getnames": "GetParameterNamesResponse", "get": "GetParameterValuesResponse", "getall": "GetParameterValuesResponse",
	"set": "SetParameterValuesResponse", "add": "AddObjectResponse", "del": "DeleteObjectResponse",
	"reboot": "RebootResponse", "factoryreset": "FactoryResetResponse", "download": "DownloadResponse",
}

func (e *Engine) onResponse(s *Session, env *cwmp.Envelope) {
	sent := s.sent
	if sent == nil || s.TaskID == 0 {
		return
	}
	if env.Method != wantResponse[sent.Kind] {
		e.recordResult(s, sent.Kind, "fault", "unexpected "+env.Method)
		e.finish(s, "failed", fmt.Sprintf("unexpected %s in reply to %s", env.Method, sent.Kind))
		return
	}
	now := time.Now().Unix()
	switch sent.Kind {
	case "getnames":
		infos := cwmp.ParseGetParameterNamesResponse(env.Body)
		e.st.Update(s.DeviceID, func(d *Device) {
			for _, i := range infos {
				p := d.Params[i.Name]
				if p == nil {
					p = &Param{}
					d.Params[i.Name] = p
				}
				p.W = 2
				if i.Writable {
					p.W = 1
				}
				if strings.HasSuffix(i.Name, ".") && p.T == "" {
					p.T = "object"
				}
				p.U = now
			}
		})
		s.gotNames += len(infos)
		if s.names == nil {
			s.names = map[string]bool{}
		}
		for _, i := range infos {
			s.names[i.Name] = true
		}
		if s.crawling {
			for _, i := range infos {
				if strings.HasSuffix(i.Name, ".") && i.Name != sent.Path && !s.crawlSeen[i.Name] {
					s.crawlQ = append(s.crawlQ, i.Name)
				}
			}
			s.sent = nil
			return
		}
		if !sent.Next {
			e.prune(s, sent.Path)
		}
		e.advance(s, "ok", fmt.Sprintf("%d names", len(infos)))
	case "get", "getall":
		pvs := cwmp.ParseGetParameterValuesResponse(env.Body)
		e.st.Update(s.DeviceID, func(d *Device) {
			for _, p := range pvs {
				d.setParam(p.Name, p.Value, p.Type, now)
			}
		})
		s.gotValues += len(pvs)
		if sent.Kind == "get" {
			e.advance(s, "ok", fmt.Sprintf("%d values", len(pvs)))
		} else {
			s.sent = nil // next() sends the next chunk, or completes the op
		}
	case "set":
		status := cwmp.ParseStatus(env.Body)
		e.st.Update(s.DeviceID, func(d *Device) {
			for _, p := range sent.Params {
				d.setParam(p.Name, p.Value, p.Type, now)
			}
		})
		detail := "applied"
		if status == 1 {
			detail = "saved; a reboot or reconnect may be needed before it takes effect"
		}
		e.advance(s, "ok", detail)
	case "add":
		inst, _ := cwmp.ParseAddObjectResponse(env.Body)
		if inst == "" {
			e.recordResult(s, "add", "fault", "no instance number returned")
			e.finish(s, "failed", "AddObject returned no instance number")
			return
		}
		if sent.Save != "" {
			e.st.UpdateTask(s.DeviceID, s.TaskID, func(d *Device, t *Task) {
				if t.Vars == nil {
					t.Vars = map[string]string{}
				}
				t.Vars[sent.Save] = inst
			})
		}
		made := sent.Path + inst + "."
		e.st.UpdateTask(s.DeviceID, s.TaskID, func(d *Device, t *Task) {
			d.Params[made] = &Param{T: "object", W: 1, U: now}
			if t.Undo {
				t.Made = append(t.Made, made)
			}
		})
		e.advance(s, "ok", "created instance "+inst)
	case "del":
		e.st.Update(s.DeviceID, func(d *Device) {
			for n := range d.Params {
				if strings.HasPrefix(n, sent.Path) {
					delete(d.Params, n)
				}
			}
		})
		e.advance(s, "ok", "deleted")
	case "reboot":
		e.advance(s, "ok", "device accepted the reboot request")
	case "factoryreset":
		e.advance(s, "ok", "device accepted the factory reset request")
	case "download":
		status := cwmp.ParseStatus(env.Body)
		d := "download started; the device reports the outcome with TransferComplete"
		if status == 0 {
			d = "download completed"
		}
		e.advance(s, "ok", d)
	}
}

func (e *Engine) onFault(s *Session, f *cwmp.Fault) {
	sent := s.sent
	if sent == nil || s.TaskID == 0 || f == nil {
		return
	}
	switch {
	case sent.Kind == "getall":
		if len(sent.Names) > 1 { // bisect: find the unreadable parameter(s)
			mid := len(sent.Names) / 2
			s.bulk = append([][]string{sent.Names[:mid], sent.Names[mid:]}, s.bulk...)
		} else {
			s.skipped++
		}
		s.sent = nil
		return
	case sent.Kind == "getnames" && !s.crawling && !sent.Next:
		// the device refused the whole-tree request: walk it level by level
		s.crawling, s.crawlSeen, s.crawlQ = true, map[string]bool{}, []string{sent.Path}
		s.sent = nil
		return
	case sent.Kind == "getnames" && s.crawling:
		s.skipped++
		s.sent = nil
		return
	}
	e.recordResult(s, sent.Kind, "fault", f.String())
	e.finish(s, "failed", f.String())
}

// ---------------------------------------------------------------- connection request

// ConnectionRequest asks the device to open a session now (HTTP GET to the
// ConnectionRequestURL it reported, with Digest/Basic credentials).
func (e *Engine) ConnectionRequest(devID string) error {
	var raw, user, pass, from string
	if !e.st.View(devID, func(d *Device) { raw, user, pass, from = d.ConnReqURL, d.CRUser, d.CRPass, d.IP }) {
		return errors.New("unknown device")
	}
	if raw == "" {
		return errors.New("the device has not reported a ConnectionRequestURL yet")
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return fmt.Errorf("unusable ConnectionRequestURL %q", raw)
	}
	// only ever the address that the device itself came from, whatever it wrote into its URL
	if from != "" {
		if port := u.Port(); port != "" {
			u.Host = net.JoinHostPort(from, port)
		} else {
			u.Host = from
		}
	}
	if user == "" && pass == "" {
		user, pass = e.cfg.CRUser, e.cfg.CRPass
	}
	hc := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	ca := &cwmp.ClientAuth{User: user, Pass: pass}
	resp, err := ca.Do(hc, http.MethodGet, u.String(), nil, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))
	if resp.StatusCode == http.StatusOK || resp.StatusCode == http.StatusNoContent {
		return nil
	}
	if resp.StatusCode == http.StatusUnauthorized {
		return errors.New("device rejected the connection-request credentials (HTTP 401)")
	}
	return fmt.Errorf("device answered HTTP %d", resp.StatusCode)
}
