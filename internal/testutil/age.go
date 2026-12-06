package testutil

import (
	"testing"

	"filippo.io/age"
)

// NewX25519Identity makes a throwaway X25519 age identity for one test. The
// tests keep X25519 because lo, the stores, their .sops.yaml rules and the
// sops CLI use X25519 (age1) recipients. Its private half stays in the
// test: no output, name or message carries it. This is the one call of the
// deprecated generator in the tests.
func NewX25519Identity(t *testing.T) *age.X25519Identity {
	t.Helper()
	id, err := age.GenerateX25519Identity() //nolint:staticcheck // SA1019: lo and the sops CLI use X25519 (age1) recipients, so the tests need X25519 keys.
	if err != nil {
		t.Fatal(err)
	}
	return id
}
