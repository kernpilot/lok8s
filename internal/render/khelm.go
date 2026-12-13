//go:build inprocess

package render

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"strconv"
	"strings"

	"github.com/mgoltzsche/khelm/v2/pkg/config"
	"github.com/mgoltzsche/khelm/v2/pkg/helm"
	"sigs.k8s.io/kustomize/kyaml/yaml"

	"github.com/kernpilot/lok8s/internal/toolchain"
)

// The khelm pin. github.com/mgoltzsche/khelm/v2 v2.9.0 is the SAME release
// the toolchain pins as the ChartRenderer binary (internal/toolchain
// pins.go — drift-tested against go.mod and the generated .bin/b.yaml;
// a downstream project pins khelm with kustomize v5.8.1 as the pair
// proven to reproduce its committed artifacts byte for byte). Its go.mod
// requires helm.sh/helm/v3 v3.22.1, the helm of the binary
// (toolchain.KhelmHelmVersion). The root go.mod pins helm v3.22.2, a helm
// security release, so the linked khelm renders with helm v3.22.2
// (toolchain.HelmVersion), one patch release after the helm of the binary
// (the deviations catalogue of docs/reference/go-migration.md). The version
// strings only feed the "Running khelm …" log line the binary prints
// (stderr, swallowed by kustomize unless the plugin fails).
const (
	khelmVersion = toolchain.KhelmVersion
	helmVersion  = toolchain.HelmVersion
)

// khelm's environment contract (cmd/khelm/root.go at v2.9.0).
const (
	envKustomizePluginConfig = "KUSTOMIZE_PLUGIN_CONFIG_STRING"
	envTrustAnyRepo          = "KHELM_TRUST_ANY_REPO"
	envKhelmDebug            = "KHELM_DEBUG"
	envHelmDebug             = "HELM_DEBUG"
	flagTrustAnyRepo         = "trust-any-repo"
)

// runChartRenderer is khelm v2.9.0's kustomize-plugin mode
// (cmd/khelm: Execute → runAsKustomizePlugin), as a library call:
//
//  1. helm.NewHelm() — helm's cli.New() settings (HELM_* env, the same
//     repository cache under $HELM_REPOSITORY_CACHE / XDG cache the binary
//     used, so chart downloads hit the same cache), Debug from
//     KHELM_DEBUG/HELM_DEBUG, TrustAnyRepository from KHELM_TRUST_ANY_REPO.
//  2. The generator config from KUSTOMIZE_PLUGIN_CONFIG_STRING (kustomize
//     exports it alongside the argv[1] temp file; the file is the fallback
//     for a config too long for the environment — the binary would have
//     had no plugin mode at all in that case).
//  3. config.ReadGeneratorConfig: strict decode, metadata.name/namespace
//     applied as the release name/namespace, defaults (namespace
//     "default", helm's default kubeVersion, keyring).
//  4. h.Render with the cwd as BaseDir (kustomize runs the plugin in the
//     kustomization root), cancelled through ctx (main's SIGINT/SIGTERM
//     watch).
//  5. The resources written as khelm's internal/output.Marshal does: the
//     kyaml encoder (2-space indent), one Encode per RNode document, Close.
//     That package is internal to khelm, so the four lines are repeated
//     here verbatim.
func runChartRenderer(ctx context.Context, args []string, stdout, stderr io.Writer) error {
	log.SetFlags(0)
	log.SetOutput(stderr)
	debug, _ := strconv.ParseBool(os.Getenv(envKhelmDebug))
	helmDebug, _ := strconv.ParseBool(os.Getenv(envHelmDebug))
	h := helm.NewHelm()
	h.Settings.Debug = debug || helmDebug
	if trustAnyRepo, ok := os.LookupEnv(envTrustAnyRepo); ok {
		trust, _ := strconv.ParseBool(trustAnyRepo)
		h.TrustAnyRepository = &trust
	}

	generatorYAML, ok := os.LookupEnv(envKustomizePluginConfig)
	if !ok {
		if len(args) < 2 || args[1] == "" {
			return errors.New("no generator config: " + envKustomizePluginConfig + " is unset and no config file argument was given")
		}
		raw, err := os.ReadFile(args[1])
		if err != nil {
			return fmt.Errorf("read generator config %s: %w", args[1], err)
		}
		generatorYAML = string(raw)
	}

	log.Println("Running khelm", fmt.Sprintf("%s (helm %s)", khelmVersion, helmVersion))

	req, err := config.ReadGeneratorConfig(strings.NewReader(generatorYAML))
	if err != nil {
		return err
	}
	resources, err := h.Render(ctx, &req.ChartConfig)
	if helm.IsUntrustedRepository(err) {
		log.Printf("HINT: access to untrusted repositories can be enabled using env var %s=true or option --%s", envTrustAnyRepo, flagTrustAnyRepo)
	}
	if err != nil {
		return err
	}
	return marshalResources(resources, stdout)
}

// marshalResources is khelm's internal/output.Marshal.
func marshalResources(resources []*yaml.RNode, w io.Writer) error {
	enc := yaml.NewEncoder(w)
	for i, r := range resources {
		if err := enc.Encode(r.Document()); err != nil {
			return fmt.Errorf("marshal resource %d: %w", i, err)
		}
	}
	if err := enc.Close(); err != nil {
		return fmt.Errorf("close marshaller: %w", err)
	}
	return nil
}
