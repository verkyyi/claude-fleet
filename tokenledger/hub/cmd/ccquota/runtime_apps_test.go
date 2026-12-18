package main

import (
	"crypto/ed25519"
	"crypto/x509"
	"os"
	"path/filepath"
	"testing"
)

func TestRuntimePartnerSigner(t *testing.T) {
	file := filepath.Join(t.TempDir(), "signer")
	get := func(string) string { return file }
	if runtimeSignerFromEnv(get) != nil {
		t.Fatal("missing file enabled signer")
	}
	if err := os.WriteFile(file, []byte("wrong key"), 0600); err != nil {
		t.Fatal(err)
	}
	if runtimeSignerFromEnv(get) != nil {
		t.Fatal("bad file enabled signer")
	}
	_, signer, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(signer)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, der, 0600); err != nil {
		t.Fatal(err)
	}
	if !runtimeSignerFromEnv(get).Equal(signer) {
		t.Fatal("mounted signer missing")
	}
}

func TestRuntimeAppConfig(t *testing.T) {
	env := map[string]string{"CCQUOTA_RUNTIME_GOOGLE_CLIENT_ID": "fixture", "CCQUOTA_RUNTIME_SLACK_CLIENT_SECRET": "unit-only"}
	get := func(k string) string { return env[k] }
	if len(runtimeAppsFromEnv(get)) != 0 {
		t.Fatal("incomplete credentials enabled an app")
	}
	f := filepath.Join(t.TempDir(), "client")
	if err := os.WriteFile(f, []byte("from-file\n"), 0600); err != nil {
		t.Fatal(err)
	}
	env["CCQUOTA_RUNTIME_GOOGLE_CLIENT_SECRET_FILE"] = f
	env["CCQUOTA_RUNTIME_SLACK_CLIENT_ID"] = "slack-test"
	apps := runtimeAppsFromEnv(get)
	if len(apps) != 2 || apps["google"].Secret != "from-file" || apps["slack"].ID != "slack-test" {
		t.Fatal("OAuth app config not loaded")
	}
}
