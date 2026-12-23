// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"
)

func TestCLIProduceVerifyAndAPIFixtures(t *testing.T) {
	privateKey := ed25519.NewKeyFromSeed(bytes.Repeat([]byte{0x42}, ed25519.SeedSize))
	keyPath := filepath.Join(t.TempDir(), "fixture.key")
	if err := os.WriteFile(keyPath, []byte(base64.StdEncoding.EncodeToString(privateKey)), 0o600); err != nil {
		t.Fatal(err)
	}
	output := t.TempDir()
	receiptPath := filepath.Join(output, "receipt.json")
	handoffPath := filepath.Join(output, "handoff.json")
	if err := run([]string{
		"produce", "-spec", "../../testdata/spec.json", "-key", keyPath, "-trust", "../../testdata/trust.json",
		"-receipt", receiptPath, "-handoff", handoffPath, "-at", "2026-02-03T04:06:06Z", "-buffer", "4096",
	}); err != nil {
		t.Fatal(err)
	}
	for name, actualPath := range map[string]string{"valid.receipt.json": receiptPath, "handoff.json": handoffPath} {
		actual, err := os.ReadFile(actualPath)
		if err != nil {
			t.Fatal(err)
		}
		expected, err := os.ReadFile(filepath.Join("../../testdata", name))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(bytes.TrimSpace(actual), bytes.TrimSpace(expected)) {
			t.Fatalf("CLI %s does not reproduce committed fixture", name)
		}
	}
	verificationPath := filepath.Join(output, "verification.json")
	if err := run([]string{
		"verify", "-receipt", receiptPath, "-trust", "../../testdata/trust.json", "-at", "2026-02-03T04:06:06Z",
		"-observed-sha256", "19e599bcd433d88336df2d2f0abc4c871c2275105783981e76d88138e44816bb",
		"-source-repository", "https://models.example.test/crashoverride/fixture-transformer",
		"-source-revision", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "-out", verificationPath,
	}); err != nil {
		t.Fatal(err)
	}
	if err := run([]string{
		"verify", "-receipt", receiptPath, "-trust", "../../testdata/trust.json", "-at", "2026-02-03T04:06:06Z",
		"-observed-sha256", "0000000000000000000000000000000000000000000000000000000000000000", "-out", verificationPath,
	}); err == nil {
		t.Fatal("CLI accepted an observed hash mismatch")
	}
	apiPath := filepath.Join(output, "api.json")
	if err := run([]string{
		"api", "-handoff", handoffPath, "-trust", "../../testdata/trust.json", "-at", "2026-02-03T04:06:06Z", "-out", apiPath,
	}); err != nil {
		t.Fatal(err)
	}
	actualAPI, _ := os.ReadFile(apiPath)
	expectedAPI, _ := os.ReadFile("../../testdata/api-request.json")
	if !bytes.Equal(bytes.TrimSpace(actualAPI), bytes.TrimSpace(expectedAPI)) {
		t.Fatal("CLI API request differs from committed compatibility fixture")
	}
}
