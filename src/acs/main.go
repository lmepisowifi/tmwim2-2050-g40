// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

// Command acsd is the TR-069 (CWMP) server of the module "Access Points": WiFi access points and routers that speak TR-069 connect to it and are
// managed from the web interface (www2/acs.html, www2/cgi-bin/acs.cgi). acs_ctl.sh starts it. No third-party code.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"tr069acs/internal/cwmp"
)

var version = "dev"

type Config struct {
	CWMPListen     string
	UIListen       string
	DataDir        string
	AuthMode       string
	CPEUser        string
	CPEPass        string
	Token          string
	CRUser         string
	CRPass         string
	TLSCert        string
	TLSKey         string
	XMLLogMax      int
	XMLLogFile     string
	SessionTimeout time.Duration
	EmptyReply200  bool
	Provision      bool
}

type credFile struct {
	CPEUser string `json:"cpeUser"`
	CPEPass string `json:"cpePass"`
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

// loadCredentials fills in any credential not given on the command line from
// <data>/credentials.json, generating and saving random ones on first run, so
// the server never starts with a well-known default password.
func loadCredentials(cfg *Config) (generated bool) {
	path := filepath.Join(cfg.DataDir, "credentials.json")
	var cf credFile
	if raw, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(raw, &cf)
	}
	orig := cf
	if cf.CPEUser == "" {
		cf.CPEUser = "acs"
	}
	if cf.CPEPass == "" {
		cf.CPEPass = cwmp.RandHex(8)
	}
	if cf != orig {
		raw, _ := json.MarshalIndent(cf, "", "  ")
		if err := os.WriteFile(path, raw, 0o600); err != nil {
			log.Fatalf("cannot save credentials: %v", err)
		}
		generated = true
	}
	pick := func(flagVal, saved string) string {
		if flagVal != "" {
			return flagVal
		}
		return saved
	}
	cfg.CPEUser, cfg.CPEPass = pick(cfg.CPEUser, cf.CPEUser), pick(cfg.CPEPass, cf.CPEPass)
	return generated
}

func main() {
	cfg := &Config{}
	flag.StringVar(&cfg.CWMPListen, "cwmp-listen", envOr("ACS_CWMP_LISTEN", "0.0.0.0:7557"), "address the CPEs connect to")
	flag.StringVar(&cfg.UIListen, "api-listen", envOr("ACS_API_LISTEN", "127.0.0.1:7558"), "address of the API for the web interface")
	flag.StringVar(&cfg.DataDir, "data", envOr("ACS_DATA", "./data"), "directory for device data and credentials")
	flag.StringVar(&cfg.AuthMode, "auth", envOr("ACS_AUTH", "both"), "how CPEs authenticate to the ACS: digest, basic, both or none")
	flag.StringVar(&cfg.CPEUser, "cpe-user", os.Getenv("ACS_CPE_USER"), "username the CPEs must present (default: generated)")
	flag.StringVar(&cfg.CPEPass, "cpe-pass", os.Getenv("ACS_CPE_PASS"), "password the CPEs must present (default: generated)")
	flag.StringVar(&cfg.CRUser, "cr-user", os.Getenv("ACS_CR_USER"), "default connection-request username for devices without their own")
	flag.StringVar(&cfg.CRPass, "cr-pass", os.Getenv("ACS_CR_PASS"), "default connection-request password for devices without their own")
	flag.StringVar(&cfg.TLSCert, "tls-cert", os.Getenv("ACS_TLS_CERT"), "TLS certificate for the CWMP listener (enables https)")
	flag.StringVar(&cfg.TLSKey, "tls-key", os.Getenv("ACS_TLS_KEY"), "TLS key for the CWMP listener")
	flag.IntVar(&cfg.XMLLogMax, "xml-log", 0, "number of raw SOAP messages kept in memory for the UI (0 disables)")
	flag.StringVar(&cfg.XMLLogFile, "xml-log-file", os.Getenv("ACS_XML_LOG_FILE"), "also append raw SOAP messages to this file (debugging)")
	flag.DurationVar(&cfg.SessionTimeout, "session-timeout", 2*time.Minute, "drop a CWMP session after this much silence")
	flag.BoolVar(&cfg.EmptyReply200, "empty-reply-200", false, "end sessions with an empty HTTP 200 instead of 204 (for CPEs that dislike 204)")
	flag.BoolVar(&cfg.Provision, "provision", true, "give a new device a login for connection requests and let it report every 5 minutes")
	showVersion := flag.Bool("version", false, "print version and exit")
	flag.Parse()
	cfg.Token = os.Getenv("ACS_TOKEN")
	if *showVersion {
		fmt.Println("acsd", version)
		return
	}
	switch cfg.AuthMode {
	case "digest", "basic", "both", "none":
	default:
		log.Fatalf("-auth must be digest, basic, both or none")
	}
	if (cfg.TLSCert == "") != (cfg.TLSKey == "") {
		log.Fatalf("-tls-cert and -tls-key must be given together")
	}
	if err := os.MkdirAll(cfg.DataDir, 0o700); err != nil {
		log.Fatalf("data dir: %v", err)
	}
	if loadCredentials(cfg) {
		log.Printf("generated credentials, saved to %s", filepath.Join(cfg.DataDir, "credentials.json"))
	}
	if cfg.AuthMode == "none" {
		log.Printf("WARNING: -auth none lets anyone who can reach %s act as a device", cfg.CWMPListen)
	}

	st, err := OpenStore(cfg.DataDir)
	if err != nil {
		log.Fatalf("store: %v", err)
	}
	xl := NewXMLLog(cfg.XMLLogMax, cfg.XMLLogFile)
	cpeAuth := cwmp.NewAuthenticator("tr069-acs", cfg.CPEUser, cfg.CPEPass, cfg.AuthMode)
	eng := NewEngine(cfg, st, cpeAuth, xl)
	api := &API{cfg: cfg, st: st, eng: eng, xl: xl}

	stop := make(chan struct{})
	flushed := make(chan struct{})
	go func() { st.RunFlusher(stop); close(flushed) }()
	go eng.RunJanitor(stop)

	cwmpSrv := &http.Server{Addr: cfg.CWMPListen, Handler: eng, ReadHeaderTimeout: 10 * time.Second, MaxHeaderBytes: 16 << 10, ReadTimeout: 90 * time.Second, WriteTimeout: 120 * time.Second, IdleTimeout: 120 * time.Second}
	uiSrv := &http.Server{Addr: cfg.UIListen, Handler: api, ReadTimeout: 30 * time.Second, WriteTimeout: 60 * time.Second, IdleTimeout: 120 * time.Second}

	go func() {
		log.Printf("CWMP listening on %s (auth=%s, tls=%v)", cfg.CWMPListen, cfg.AuthMode, cfg.TLSCert != "")
		var err error
		if cfg.TLSCert != "" {
			err = cwmpSrv.ListenAndServeTLS(cfg.TLSCert, cfg.TLSKey)
		} else {
			err = cwmpSrv.ListenAndServe()
		}
		if err != http.ErrServerClosed {
			log.Fatalf("cwmp server: %v", err)
		}
	}()
	go func() {
		log.Printf("API listening on %s", cfg.UIListen)
		if err := uiSrv.ListenAndServe(); err != http.ErrServerClosed {
			log.Fatalf("ui server: %v", err)
		}
	}()

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	<-sig
	log.Printf("shutting down")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = cwmpSrv.Shutdown(ctx)
	_ = uiSrv.Shutdown(ctx)
	close(stop)
	<-flushed
}
