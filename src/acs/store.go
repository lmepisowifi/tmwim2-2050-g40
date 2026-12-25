// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package main

import (
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"tr069acs/internal/cwmp"
)

// ---------------------------------------------------------------- data model

// Param is one cached device parameter. W: 0 unknown, 1 writable, 2 read-only
// (as reported by GetParameterNames). For objects (names ending in ".") W=1
// means instances can be added or deleted.
type Param struct {
	V string `json:"v"`
	T string `json:"t,omitempty"`
	W uint8  `json:"w,omitempty"`
	U int64  `json:"u,omitempty"`
}

type Device struct {
	ID              string            `json:"id"`
	Manufacturer    string            `json:"manufacturer"`
	OUI             string            `json:"oui"`
	ProductClass    string            `json:"productClass"`
	Serial          string            `json:"serial"`
	SoftwareVersion string            `json:"softwareVersion,omitempty"`
	HardwareVersion string            `json:"hardwareVersion,omitempty"`
	Root            string            `json:"root"` // "InternetGatewayDevice." or "Device."
	NS              string            `json:"ns,omitempty"`
	ConnReqURL      string            `json:"connReqUrl,omitempty"`
	CRUser          string            `json:"crUser,omitempty"`
	CRPass          string            `json:"crPass,omitempty"`
	IP              string            `json:"ip,omitempty"`
	FirstSeen       int64             `json:"firstSeen"`
	LastInform      int64             `json:"lastInform"`
	LastEvents      []string          `json:"lastEvents,omitempty"`
	Discovered      bool              `json:"discovered"`
	Provisioned     bool              `json:"provisioned,omitempty"`
	Params          map[string]*Param `json:"params"`
	Tasks           []*Task           `json:"tasks"`
	seen            time.Time         // of the last report; not LastInform, because the router's clock can be set in between
}

type Op struct {
	Kind      string            `json:"kind"` // getnames get getall set add del reboot factoryreset download
	Path      string            `json:"path,omitempty"`
	NextLevel bool              `json:"nextLevel,omitempty"`
	Paths     []string          `json:"paths,omitempty"`
	Params    []cwmp.ParamValue `json:"params,omitempty"`
	Refs      []int             `json:"refs,omitempty"` // which of Params have a value with ${...} in it
	Save      string            `json:"save,omitempty"` // variable that receives an AddObject instance number
	FileType  string            `json:"fileType,omitempty"`
	URL       string            `json:"url,omitempty"`
	User      string            `json:"user,omitempty"`
	Pass      string            `json:"pass,omitempty"`
	Target    string            `json:"target,omitempty"`
}

type OpResult struct {
	Kind   string `json:"kind"`
	Status string `json:"status"` // ok, fault
	Detail string `json:"detail,omitempty"`
}

type Task struct {
	ID       int64             `json:"id"`
	Title    string            `json:"title"`
	Ops      []Op              `json:"ops"`
	State    string            `json:"state"` // pending running done failed cancelled
	Idx      int               `json:"idx"`
	Vars     map[string]string `json:"vars,omitempty"`
	Results  []OpResult        `json:"results,omitempty"`
	Error    string            `json:"error,omitempty"`
	Attempts int               `json:"attempts"`
	Undo     bool              `json:"undo,omitempty"` // when it fails, remove what it had added
	Made     []string          `json:"made,omitempty"`
	OnDone   string            `json:"onDone,omitempty"`
	SetCR    *CRCreds          `json:"setCR,omitempty"` // adopted as the device's connection-request login once the task succeeds
	Created  int64             `json:"created"`
	Updated  int64             `json:"updated"`
}

func (d *Device) task(id int64) *Task {
	for _, t := range d.Tasks {
		if t.ID == id {
			return t
		}
	}
	return nil
}

func isSecretName(name string) bool {
	leaf := name
	if i := strings.LastIndex(name, "."); i >= 0 {
		leaf = name[i+1:]
	}
	l := strings.ToLower(leaf)
	return strings.Contains(l, "password") || strings.Contains(l, "passphrase") ||
		l == "presharedkey" || strings.HasPrefix(l, "wepkey") || strings.Contains(l, "psk") && !strings.Contains(l, "auth")
}

// setParam records a value. Devices usually read passwords back as empty, so
// an empty read never overwrites a value we know.
func (d *Device) setParam(name, val, typ string, now int64) {
	p := d.Params[name]
	if p == nil {
		p = &Param{}
		d.Params[name] = p
	}
	if !(val == "" && p.V != "" && isSecretName(name)) {
		p.V = val
	}
	if typ != "" {
		p.T = cwmp.NormType(typ)
	}
	p.U = now
}

// ---------------------------------------------------------------- store

type Store struct {
	mu       sync.RWMutex
	dir      string
	devs     map[string]*Device
	dirty    map[string]bool
	saved    map[string]string // what is in the flash now
	nextTask int64
}

// maxDevices: each one takes about 1 MB of the router's memory
const maxDevices = 40

const refreshTitle = "Refresh values"

// keep is what goes to the flash: who the device is, its login, the passwords (it never tells them again) and what is still to be done. The
// rest is read from the device at its first contact after a start. A device reports every few minutes; writing that down would wear out the flash.
func keep(d *Device) ([]byte, error) {
	c := *d
	c.LastInform, c.LastEvents, c.Discovered, c.Tasks = 0, nil, false, nil
	c.Params = map[string]*Param{}
	for n, p := range d.Params {
		if p.V != "" && isSecretName(n) {
			c.Params[n] = &Param{V: p.V, T: p.T, W: p.W}
		}
	}
	for _, t := range d.Tasks {
		if t.Title == refreshTitle { // the page asks again at the next look
			continue
		}
		if t.State == "pending" || t.State == "running" && t.OnDone == "" {
			k := *t
			k.State, k.Idx, k.Vars, k.Results, k.Updated, k.Attempts = "pending", 0, nil, nil, 0, 0
			if t.State == "running" && nonIdempotentBefore(t, len(t.Ops)) {
				continue // a restart in the middle must not reboot a device again or make a second profile
			}
			if t.OnDone != "discover" {
				c.Tasks = append(c.Tasks, &k)
			}
		}
	}
	return json.Marshal(&c)
}

func sanitizeID(s string) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '.', r == '-', r == '_':
			b.WriteRune(r)
		default:
			b.WriteRune('_')
		}
	}
	return b.String()
}

func deviceIDFrom(d cwmp.DeviceID) string {
	var parts []string
	for _, p := range []string{d.OUI, d.ProductClass, d.SerialNumber} {
		if strings.TrimSpace(p) != "" {
			parts = append(parts, strings.TrimSpace(p))
		}
	}
	return sanitizeID(strings.Join(parts, "-"))
}

func OpenStore(dir string) (*Store, error) {
	if err := os.MkdirAll(filepath.Join(dir, "devices"), 0o700); err != nil {
		return nil, err
	}
	s := &Store{dir: dir, devs: map[string]*Device{}, dirty: map[string]bool{}, saved: map[string]string{}, nextTask: time.Now().Unix()}
	files, _ := filepath.Glob(filepath.Join(dir, "devices", "*.json"))
	for _, f := range files {
		raw, err := os.ReadFile(f)
		if err != nil {
			log.Printf("store: read %s: %v", f, err)
			continue
		}
		var d Device
		if err := json.Unmarshal(raw, &d); err != nil || d.ID == "" {
			log.Printf("store: skipping unreadable %s: %v", f, err)
			continue
		}
		if d.Params == nil {
			d.Params = map[string]*Param{}
		}
		for _, t := range d.Tasks {
			if t.ID >= s.nextTask {
				s.nextTask = t.ID + 1
			}
			if t.State == "running" { // the ACS restarted mid-task: run it again
				t.State, t.Idx, t.Vars = "pending", 0, nil
			}
		}
		s.devs[d.ID] = &d
		s.saved[d.ID] = string(raw)
	}
	return s, nil
}

func (s *Store) path(id string) string {
	return filepath.Join(s.dir, "devices", sanitizeID(id)+".json")
}

// Flush writes every modified device to disk atomically.
func (s *Store) Flush() {
	s.mu.Lock()
	var ids []string
	for id := range s.dirty {
		ids = append(ids, id)
	}
	blobs := map[string][]byte{}
	for _, id := range ids {
		if d := s.devs[id]; d != nil {
			raw, err := keep(d)
			if err != nil {
				log.Printf("store: marshal %s: %v", id, err)
				continue
			}
			if s.saved[id] != string(raw) {
				blobs[id] = raw
			}
		}
		delete(s.dirty, id)
	}
	s.mu.Unlock()
	for id, raw := range blobs {
		tmp := s.path(id) + ".tmp"
		if err := os.WriteFile(tmp, raw, 0o600); err != nil {
			log.Printf("store: write %s: %v", id, err)
			continue
		}
		if err := os.Rename(tmp, s.path(id)); err != nil {
			log.Printf("store: rename %s: %v", id, err)
			continue
		}
		s.mu.Lock()
		s.saved[id] = string(raw)
		if s.devs[id] == nil { // deleted meanwhile
			_ = os.Remove(s.path(id))
		}
		s.mu.Unlock()
	}
}

func (s *Store) RunFlusher(stop <-chan struct{}) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			s.Flush()
		case <-stop:
			s.Flush()
			return
		}
	}
}

// View runs fn with a read lock. fn must not retain the device or mutate it.
func (s *Store) View(id string, fn func(d *Device)) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	d := s.devs[id]
	if d == nil {
		return false
	}
	fn(d)
	return true
}

// Update runs fn with the write lock and marks the device for saving.
func (s *Store) Update(id string, fn func(d *Device)) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	d := s.devs[id]
	if d == nil {
		return false
	}
	fn(d)
	s.dirty[id] = true
	return true
}

// UpsertDevice returns the device, creating it when needed, and applies fn.
func (s *Store) UpsertDevice(id string, fn func(d *Device, created bool)) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	d := s.devs[id]
	created := false
	if d == nil {
		if len(s.devs) >= maxDevices {
			return false
		}
		d = &Device{ID: id, Root: "InternetGatewayDevice.", Params: map[string]*Param{}, FirstSeen: time.Now().Unix()}
		s.devs[id] = d
		created = true
	}
	fn(d, created)
	s.dirty[id] = true
	return true
}

func (s *Store) Delete(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.devs[id] == nil {
		return false
	}
	delete(s.devs, id)
	delete(s.dirty, id)
	delete(s.saved, id)
	_ = os.Remove(s.path(id))
	return true
}

func (s *Store) IDs() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	ids := make([]string, 0, len(s.devs))
	for id := range s.devs {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

// ---------------------------------------------------------------- tasks

type CRCreds struct {
	User string `json:"user"`
	Pass string `json:"pass"`
}

func (s *Store) AddTask(devID, title string, ops []Op, onDone string) (*Task, error) {
	return s.AddTaskMod(devID, title, ops, onDone, nil)
}

// AddTaskMod is AddTask with a hook that can adjust the task before it becomes
// visible to sessions.
func (s *Store) AddTaskMod(devID, title string, ops []Op, onDone string, mod func(*Task)) (*Task, error) {
	var out *Task
	ok := s.Update(devID, func(d *Device) {
		s.nextTask++
		now := time.Now().Unix()
		t := &Task{ID: s.nextTask, Title: title, Ops: ops, State: "pending", OnDone: onDone, Created: now, Updated: now}
		if mod != nil {
			mod(t)
		}
		d.Tasks = append(d.Tasks, t)
		pruneTasks(d)
		c := *t
		out = &c
	})
	if !ok {
		return nil, fmt.Errorf("unknown device %q", devID)
	}
	return out, nil
}

func pruneTasks(d *Device) {
	const max = 30
	if len(d.Tasks) <= max {
		return
	}
	var kept []*Task
	drop := len(d.Tasks) - max
	for _, t := range d.Tasks {
		if drop > 0 && t.State != "pending" && t.State != "running" {
			drop--
			continue
		}
		kept = append(kept, t)
	}
	d.Tasks = kept
}

// StartNext claims the oldest pending task of the device for a session.
func (s *Store) StartNext(devID string) *Task {
	var out *Task
	s.Update(devID, func(d *Device) {
		for _, t := range d.Tasks {
			if t.State == "pending" {
				t.State, t.Idx, t.Vars, t.Results, t.Error = "running", 0, map[string]string{}, nil, ""
				t.Attempts++
				t.Updated = time.Now().Unix()
				c := *t
				out = &c
				return
			}
		}
	})
	return out
}

// TaskCopy returns a copy of the task, or nil.
func (s *Store) TaskCopy(devID string, id int64) *Task {
	var out *Task
	s.View(devID, func(d *Device) {
		if t := d.task(id); t != nil {
			c := *t
			c.Vars = map[string]string{}
			for k, v := range t.Vars {
				c.Vars[k] = v
			}
			out = &c
		}
	})
	return out
}

func (s *Store) UpdateTask(devID string, id int64, fn func(d *Device, t *Task)) {
	s.Update(devID, func(d *Device) {
		if t := d.task(id); t != nil {
			fn(d, t)
			t.Updated = time.Now().Unix()
		}
	})
}

// HasOpenTask reports whether a pending/running task with the given onDone tag exists.
func (s *Store) HasOpenTask(devID, onDone string) bool {
	found := false
	s.View(devID, func(d *Device) {
		for _, t := range d.Tasks {
			if t.OnDone == onDone && (t.State == "pending" || t.State == "running") {
				found = true
			}
		}
	})
	return found
}
