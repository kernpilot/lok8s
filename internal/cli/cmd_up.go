package cli

// lo up — the convenience orchestrator: run header → provision dispatch →
// Tilt (`tilt ci` headless, or backgrounded `tilt up` + optional browser).
// Go port of main::up + _lo_header (.lok8s/lo).

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/bootstrap"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/tilt"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

func init() { registerPorted("up", newUpCommand) }

// upDeps are `lo up`'s seams (tests fake the dispatch and the tilt
// runner; a real Tilt/kind must never start under test).
type upDeps struct {
	dispatch func(ctx context.Context, domainName string) error
	tilt     *tilt.Context
	// lookPath is `command -v` for the browser openers (nil = exec.LookPath).
	lookPath func(tool string) bool
	// open runs the browser opener (nil = the real exec, output inherited).
	open func(tool, url string) error
}

func newUpCommand(paths *config.Paths, spec commandSpec) *cobra.Command {
	var (
		openTilt      bool
		ci            bool
		timeout       string
		allowUnpinned bool
	)
	cmd := &cobra.Command{
		Use:          "up",
		Aliases:      spec.aliases,
		Short:        spec.short,
		GroupID:      spec.group,
		Annotations:  spec.annotations(),
		Args:         argshNoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			d := ambientMainEnv(cmd, paths)
			disp := newDispatcher(cmd, paths)
			disp.Hooks.Preflight, disp.Hooks.BootstrapApply = bootstrap.ProvisionHooks(paths, disp.Runner, disp.Stdout, disp.Stderr,
				bootstrap.Options{AllowUnpinnedSubmodules: allowUnpinned})
			deps := upDeps{
				dispatch: func(ctx context.Context, domainName string) error { return disp.Dispatch(ctx, domainName, false) },
				tilt: &tilt.Context{
					Paths:  paths,
					Runner: disp.Runner,
					Out:    cmd.OutOrStdout(),
					ErrOut: cmd.ErrOrStderr(),
					Stdin:  cmd.InOrStdin(),
				},
			}
			return runUp(cmd.Context(), paths, cmd.OutOrStdout(), deps, upOptions{
				domain: d, ci: ci, timeout: timeout, openTilt: openTilt,
			})
		},
	}
	f := cmd.Flags()
	f.BoolVarP(&openTilt, "open-tilt", "o", false, "Open Tilt in a browser (interactive mode only)")
	f.BoolVar(&ci, "ci", false, "Headless: build+deploy+wait-ready via `tilt ci`, exit with real status (no TTY/browser)")
	f.StringVarP(&timeout, "timeout", "t", "", "Readiness timeout for --ci (e.g. 300s, 10m); passed to `tilt ci`")
	f.BoolVar(&allowUnpinned, "allow-unpinned-submodules", false, "Bootstrap step: render the submodules of the project as they are on disk when one that the render reads is not at the commit that the project pins or has changes. Default: stop before any change (a kind cluster only warns)")
	printTokenFlag(cmd)
	return argshFlagErrors(cmd)
}

// upOptions are `lo up`'s inputs after the flag parse.
type upOptions struct {
	// domain is the resolved domain name.
	domain string
	// ci runs the headless `tilt ci` instead of a backgrounded `tilt up`.
	ci bool
	// timeout is the readiness timeout `tilt ci` gets ("" = none).
	timeout string
	// openTilt opens the Tilt UI in a browser (interactive mode only).
	openTilt bool
}

// runUp is main::up after the flag parse.
func runUp(ctx context.Context, paths *config.Paths, out io.Writer, deps upDeps, o upOptions) error {
	writeRunHeader(out, paths, o.domain, os.Getenv("KUBECONFIG"))

	// Reconcile infra first regardless of mode (kind cluster, registries,
	// bootstrap addons) — only the post-reconcile Tilt step differs.
	if err := deps.dispatch(ctx, o.domain); err != nil {
		return dispatchExit(deps.tilt.ErrOut, err)
	}

	// Headless mode: foreground `tilt ci` (build + deploy + wait + exit
	// status). No backgrounded `tilt up`, no browser. Its exit code is
	// main::up's.
	if o.ci {
		rc, err := deps.tilt.CI(ctx, o.timeout)
		if err != nil {
			return tiltRun(err)
		}
		if rc != 0 {
			exitNow(rc)
			return ErrHandled
		}
		return nil
	}

	if err := deps.tilt.Up(ctx); err != nil {
		return tiltRun(err)
	}
	if o.openTilt {
		port := deps.tilt.Port()
		url := "http://localhost:" + port
		lookPath := deps.lookPath
		if lookPath == nil {
			lookPath = func(tool string) bool { _, err := exec.LookPath(tool); return err == nil }
		}
		open := deps.open
		if open == nil {
			open = func(tool, url string) error {
				return deps.tilt.Runner.Run(ctx, execx.Cmd{
					Name: tool, Args: []string{url}, Stdout: os.Stdout, Stderr: os.Stderr,
				})
			}
		}
		switch {
		case lookPath("xdg-open"):
			_ = open("xdg-open", url)
		case lookPath("open"):
			_ = open("open", url)
		default:
			fmt.Fprintf(out, "Tilt UI: %s\n", url)
		}
	}
	return nil
}

// writeRunHeader is _lo_header — the compact run header, replacing the bare
// kubeconfig path that used to leak from the driver:
//
//	kubehz-dev  lo · kind · v1.31.12
//	kubeconfig  .kubeconfig/kubehz-dev.yaml
//	registries  local · tls · 3
//
// The registry summary (kind clusters only) reads mode/scheme from the SPEC
// with yq's `//` semantics — see yqScalar for the `tls: false` quirk — and
// the count from the last-generated .registries.json.
//
// yqScalar reads one scalar out of a YAML file with `yq -r '.a.b // "alt"'`
// semantics: a missing/unreadable file, an absent key, a null OR a boolean
// false all yield alt (jq's `//` treats false like null — a quirk the run
// header inherits: `.spec.registries.tls // true` reads "true" for
// `tls: false`); any other scalar yields its ORIGINAL text (yq prints a
// float `1.30` as written, not re-formatted). The literal-false flavour is
// the one this header shipped with.
func yqScalar(file, alt string, keys ...string) string {
	return yqsem.OrLiteralFalse(yqsem.Lookup(yqsem.LoadNode(file), keys...), alt)
}

func writeRunHeader(out io.Writer, paths *config.Paths, domainName, kubeconfig string) {
	spec := filepath.Join(paths.Clusters, domainName, "cluster.lok8s.yaml")
	deploySpec := filepath.Join(paths.Clusters, domainName, "deploy.lok8s.yaml")
	meta, kind := "", ""
	if fsutil.FileExists(spec) {
		if k, err := domain.SpecDriver(spec, ""); err == nil {
			kind = k
		}
		meta = kind
		if kind == "lo" {
			meta += " · kind"
		}
		// A spec file with more than one YAML document (domain.SpecLayout)
		// shows no version: the two implementations read different values
		// from it, and the provision step refuses the file.
		if _, ok := domain.SpecLayout(spec); ok {
			if ver := yqScalar(spec, "", "spec", "kubernetes", "version"); ver != "" && ver != "null" {
				meta += " · " + strings.SplitN(ver, "@", 2)[0]
			}
		}
	} else if fsutil.FileExists(deploySpec) {
		meta = "deploy → " + yqScalar(deploySpec, "?", "spec", "clusterRef", "domain")
	}
	fmt.Fprintf(out, "\n  \033[1;36m%s\033[0m  \033[2m%s\033[0m\n", domainName, meta)
	fmt.Fprintf(out, "  \033[2mkubeconfig  %s\033[0m\n", strings.TrimPrefix(kubeconfig, paths.Base+"/"))

	if kind == "lo" {
		rMode, rSec, rCount := "local", "plain", "—"
		if yqScalar(spec, "false", "spec", "registries", "shared", "enabled") == "true" {
			rMode = "shared"
		}
		if yqScalar(spec, "true", "spec", "registries", "tls") == "true" {
			rSec = "tls"
		}
		if raw, err := os.ReadFile(filepath.Join(paths.Clusters, domainName, ".registries.json")); err == nil {
			// jq: `.registries | length` — null → 0; a non-JSON file → "—".
			var doc struct {
				Registries []json.RawMessage `json:"registries"`
			}
			if json.Unmarshal(raw, &doc) == nil {
				rCount = fmt.Sprint(len(doc.Registries))
			}
		}
		fmt.Fprintf(out, "  \033[2mregistries  %s · %s · %s\033[0m\n", rMode, rSec, rCount)
	}
	fmt.Fprintln(out)
}
