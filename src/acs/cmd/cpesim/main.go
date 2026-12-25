// lmepisowifi - https://github.com/lmepisowifi/tmwim2-2050-g40
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 The lmepisowifi Project - see AUTHORS

// Command cpesim runs a simulated access point against an ACS, for trying the
// ACS without hardware.
package main

import (
	"flag"
	"log"
	"time"

	"tr069acs/internal/cpesim"
)

func main() {
	var c cpesim.Config
	var interval time.Duration
	flag.StringVar(&c.ACSURL, "acs", "http://127.0.0.1:7557/acs", "ACS URL")
	flag.StringVar(&c.ACSUser, "user", "acs", "ACS username")
	flag.StringVar(&c.ACSPass, "pass", "", "ACS password")
	flag.StringVar(&c.Serial, "serial", "SIM000001", "device serial number")
	flag.StringVar(&c.CRListen, "cr-listen", "127.0.0.1:9090", "connection-request listen address")
	flag.StringVar(&c.CRUser, "cr-user", "cr", "connection-request username")
	flag.StringVar(&c.CRPass, "cr-pass", "crpass", "connection-request password")
	flag.BoolVar(&c.NoCookies, "no-cookies", false, "do not return the session cookie")
	flag.BoolVar(&c.RefuseFullTree, "refuse-full-tree", false, "fault whole-tree GetParameterNames")
	flag.BoolVar(&c.Model181, "tr181", false, "use the newer data model")
	flag.DurationVar(&interval, "interval", 5*time.Minute, "periodic inform interval")
	flag.Parse()

	s := cpesim.New(c)
	if err := s.Start(); err != nil {
		log.Fatal(err)
	}
	log.Printf("simulated device %s, connection request URL %s", s.DeviceSlug(), s.CRURL())
	for {
		if err := s.Session(); err != nil {
			log.Printf("session failed: %v", err)
		} else {
			log.Printf("session done")
		}
		time.Sleep(interval)
	}
}
