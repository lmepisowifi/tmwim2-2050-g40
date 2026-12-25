// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

package cwmp

import (
	"bytes"
	"crypto/hmac"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

func md5hex(s string) string {
	h := md5.Sum([]byte(s))
	return hex.EncodeToString(h[:])
}

func randHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// RandHex returns n random bytes hex-encoded.
func RandHex(n int) string { return randHex(n) }

// parseAuthParams parses `k=v, k="v"` lists from Authorization /
// WWW-Authenticate headers (everything after the scheme token).
func parseAuthParams(s string) map[string]string {
	out := map[string]string{}
	i := 0
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == ',' || s[i] == '\t') {
			i++
		}
		j := i
		for j < len(s) && s[j] != '=' && s[j] != ',' {
			j++
		}
		if j >= len(s) || s[j] != '=' {
			break
		}
		key := strings.ToLower(strings.TrimSpace(s[i:j]))
		j++
		var val string
		if j < len(s) && s[j] == '"' {
			j++
			var b strings.Builder
			for j < len(s) && s[j] != '"' {
				if s[j] == '\\' && j+1 < len(s) {
					j++
				}
				b.WriteByte(s[j])
				j++
			}
			val = b.String()
			j++
		} else {
			k := j
			for k < len(s) && s[k] != ',' {
				k++
			}
			val = strings.TrimSpace(s[j:k])
			j = k
		}
		out[key] = val
		i = j
	}
	return out
}

// ---------------------------------------------------------------- server side

// Authenticator verifies the credentials a CPE presents to the ACS (or the
// credentials a browser presents to the UI). Digest nonces are stateless
// (HMAC-signed timestamps) so no per-client state is kept.
type Authenticator struct {
	Realm  string
	User   string
	Pass   string
	Mode   string // "digest", "basic", "both" or "none"
	secret []byte
}

func NewAuthenticator(realm, user, pass, mode string) *Authenticator {
	sec := make([]byte, 32)
	_, _ = rand.Read(sec)
	if mode == "" {
		mode = "digest"
	}
	return &Authenticator{Realm: realm, User: user, Pass: pass, Mode: mode, secret: sec}
}

func (a *Authenticator) sig(ts string) string {
	m := hmac.New(sha256.New, a.secret)
	m.Write([]byte(ts))
	return hex.EncodeToString(m.Sum(nil))[:32]
}

func (a *Authenticator) mkNonce() string {
	ts := strconv.FormatInt(time.Now().Unix(), 16)
	return ts + "-" + a.sig(ts)
}

func (a *Authenticator) nonceState(n string) (valid, stale bool) {
	ts, sig, ok := strings.Cut(n, "-")
	if !ok || !hmac.Equal([]byte(sig), []byte(a.sig(ts))) {
		return false, false
	}
	t, err := strconv.ParseInt(ts, 16, 64)
	if err != nil {
		return false, false
	}
	if time.Since(time.Unix(t, 0)) > 30*time.Minute {
		return false, true
	}
	return true, false
}

func eq(a, b string) bool { return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1 }

// Check reports whether the request carries valid credentials. stale is true
// when the digest nonce merely expired (the challenge should say stale=true).
func (a *Authenticator) Check(r *http.Request) (ok bool, stale bool) {
	if a.Mode == "none" {
		return true, false
	}
	h := r.Header.Get("Authorization")
	if h == "" {
		return false, false
	}
	scheme, rest, _ := strings.Cut(h, " ")
	switch strings.ToLower(scheme) {
	case "basic":
		if a.Mode != "basic" && a.Mode != "both" {
			return false, false
		}
		raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(rest))
		if err != nil {
			return false, false
		}
		u, p, found := strings.Cut(string(raw), ":")
		if !found {
			return false, false
		}
		okU, okP := eq(u, a.User), eq(p, a.Pass)
		return okU && okP, false
	case "digest":
		if a.Mode != "digest" && a.Mode != "both" {
			return false, false
		}
		p := parseAuthParams(rest)
		if !eq(p["username"], a.User) {
			return false, false
		}
		valid, st := a.nonceState(p["nonce"])
		if !valid {
			return false, st
		}
		ha1 := md5hex(a.User + ":" + a.Realm + ":" + a.Pass)
		ha2 := md5hex(r.Method + ":" + p["uri"])
		var want string
		switch p["qop"] {
		case "":
			want = md5hex(ha1 + ":" + p["nonce"] + ":" + ha2)
		case "auth":
			want = md5hex(ha1 + ":" + p["nonce"] + ":" + p["nc"] + ":" + p["cnonce"] + ":auth:" + ha2)
		default:
			return false, false
		}
		return eq(strings.ToLower(p["response"]), want), false
	}
	return false, false
}

// Challenge writes a 401 with the WWW-Authenticate header(s) for the mode.
func (a *Authenticator) Challenge(w http.ResponseWriter, stale bool) {
	if a.Mode == "digest" || a.Mode == "both" {
		s := fmt.Sprintf(`Digest realm="%s", qop="auth", algorithm=MD5, nonce="%s", opaque="acs"`, a.Realm, a.mkNonce())
		if stale {
			s += ", stale=true"
		}
		w.Header().Add("WWW-Authenticate", s)
	}
	if a.Mode == "basic" || a.Mode == "both" {
		w.Header().Add("WWW-Authenticate", fmt.Sprintf(`Basic realm="%s"`, a.Realm))
	}
	w.WriteHeader(http.StatusUnauthorized)
}

// ---------------------------------------------------------------- client side

// ClientAuth performs requests that may be challenged with Digest or Basic.
// It is used for connection requests (ACS -> CPE) and by the CPE simulator
// (CPE -> ACS). The challenge is remembered so later requests are sent
// pre-authenticated, like a real CPE does within a session.
type ClientAuth struct {
	User, Pass string

	mu     sync.Mutex
	scheme string
	chal   map[string]string
	nc     int
}

func (c *ClientAuth) header(method, uri string) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch c.scheme {
	case "basic":
		return "Basic " + base64.StdEncoding.EncodeToString([]byte(c.User+":"+c.Pass))
	case "digest":
		c.nc++
		nc := fmt.Sprintf("%08x", c.nc)
		cn := randHex(8)
		realm, nonce := c.chal["realm"], c.chal["nonce"]
		ha1 := md5hex(c.User + ":" + realm + ":" + c.Pass)
		ha2 := md5hex(method + ":" + uri)
		var resp, qopPart string
		if strings.Contains(c.chal["qop"], "auth") {
			resp = md5hex(ha1 + ":" + nonce + ":" + nc + ":" + cn + ":auth:" + ha2)
			qopPart = fmt.Sprintf(`, qop=auth, nc=%s, cnonce="%s"`, nc, cn)
		} else {
			resp = md5hex(ha1 + ":" + nonce + ":" + ha2)
		}
		s := fmt.Sprintf(`Digest username="%s", realm="%s", nonce="%s", uri="%s", algorithm=MD5, response="%s"`,
			c.User, realm, nonce, uri, resp)
		if op := c.chal["opaque"]; op != "" {
			s += fmt.Sprintf(`, opaque="%s"`, op)
		}
		return s + qopPart
	}
	return ""
}

func (c *ClientAuth) learn(chals []string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, h := range chals {
		scheme, rest, _ := strings.Cut(h, " ")
		if strings.EqualFold(scheme, "digest") {
			c.scheme, c.chal, c.nc = "digest", parseAuthParams(rest), 0
			return true
		}
	}
	for _, h := range chals {
		scheme, _, _ := strings.Cut(h, " ")
		if strings.EqualFold(scheme, "basic") {
			c.scheme = "basic"
			return true
		}
	}
	return false
}

// Do sends the request, answering one 401 challenge if credentials are set.
func (c *ClientAuth) Do(hc *http.Client, method, url string, body []byte, hdr map[string]string) (*http.Response, error) {
	for attempt := 0; attempt < 2; attempt++ {
		req, err := http.NewRequest(method, url, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		for k, v := range hdr {
			req.Header.Set(k, v)
		}
		if c.User != "" {
			if h := c.header(method, req.URL.RequestURI()); h != "" {
				req.Header.Set("Authorization", h)
			}
		}
		resp, err := hc.Do(req)
		if err != nil {
			return nil, err
		}
		if resp.StatusCode != http.StatusUnauthorized || c.User == "" || attempt == 1 {
			return resp, nil
		}
		chals := resp.Header.Values("WWW-Authenticate")
		_, _ = io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if !c.learn(chals) {
			return nil, errors.New("401 without a usable Digest/Basic challenge")
		}
	}
	return nil, errors.New("authentication failed")
}
