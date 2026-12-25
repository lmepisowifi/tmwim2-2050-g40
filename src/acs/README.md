# acsd

The server of the module "Access Points": a small TR-069 (CWMP) auto configuration server that runs on the router itself. No third-party code.

- `engine.go` talks to the access points, `store.go` keeps what is known of them (only logins, passwords and open tasks go to the flash),
  `profile.go` knows the older data model (TR-098), `tr181.go` the newer one (TR-181) and what the page sees of both, `api.go` answers `www2/cgi-bin/acs.cgi`.
- `internal/cpesim` is a simulated access point for the tests. `cmd/cpesim` runs it by itself, `-tr181` for the newer model.

Tests: `go test ./...` in this folder. Build for the router, as `release.yml` does it:

    GOOS=linux GOARCH=mips GOMIPS=softfloat CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o ../../acs/acsd .

`acs/acs_ctl.sh` starts it, with the settings that keep it small in memory, and has the firewall rule.
