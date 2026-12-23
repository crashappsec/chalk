// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

// chalk-model-acquisition produces and verifies metadata-only receipts. It
// intentionally has no command that sends local model contents to an API.
package main

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	modelacquisition "github.com/crashappsec/chalk/producer/modelacquisition"
)

func readBounded(path string, maximum int) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, int64(maximum)+1))
	if err != nil {
		return nil, err
	}
	if len(data) == 0 || len(data) > maximum {
		return nil, fmt.Errorf("%s: input exceeds its byte bound or is empty", path)
	}
	return data, nil
}

func readPrivateKey(path string) (ed25519.PrivateKey, error) {
	data, err := readBounded(path, 4096)
	if err != nil {
		return nil, err
	}
	decoded, err := base64.StdEncoding.Strict().DecodeString(strings.TrimSpace(string(data)))
	if err != nil || len(decoded) != ed25519.PrivateKeySize {
		return nil, errors.New("private key must be canonical base64-encoded 64-byte Ed25519 material")
	}
	return ed25519.PrivateKey(decoded), nil
}

func verificationTime(value string) (time.Time, error) {
	if value == "" {
		return time.Now().UTC(), nil
	}
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return time.Time{}, errors.New("-at must be an RFC3339 timestamp")
	}
	return parsed.UTC(), nil
}

func writeOutput(path string, data []byte) error {
	if path == "" || path == "-" {
		_, err := os.Stdout.Write(append(data, '\n'))
		return err
	}
	directory := filepath.Dir(path)
	temporary, err := os.CreateTemp(directory, ".model-acquisition-*")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	if _, err := temporary.Write(append(data, '\n')); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Sync(); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	if err := os.Chmod(temporaryPath, 0o644); err != nil {
		return err
	}
	return os.Rename(temporaryPath, path)
}

func selectedAnchor(store *modelacquisition.TrustStore, keyID string) (modelacquisition.TrustAnchor, error) {
	var selected *modelacquisition.TrustAnchor
	for i := range store.Keys {
		if store.Keys[i].KeyID == keyID {
			if selected != nil {
				return modelacquisition.TrustAnchor{}, errors.New("duplicate signer in trust store")
			}
			selected = &store.Keys[i]
		}
	}
	if selected == nil {
		return modelacquisition.TrustAnchor{}, errors.New("receipt signer is not present in trust store")
	}
	return *selected, nil
}

func runProduce(args []string) error {
	flags := flag.NewFlagSet("produce", flag.ContinueOnError)
	specPath := flags.String("spec", "", "local acquisition spec JSON")
	keyPath := flags.String("key", "", "base64 Ed25519 private key file")
	trustPath := flags.String("trust", "", "pinned trust store JSON")
	receiptPath := flags.String("receipt", "", "receipt output path, or -")
	handoffPath := flags.String("handoff", "", "Hydraulics handoff output path, or -")
	atFlag := flags.String("at", "", "verification time (RFC3339); default now")
	buffer := flags.Int("buffer", modelacquisition.DefaultBuffer, "streaming buffer size")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *specPath == "" || *keyPath == "" || *trustPath == "" || *receiptPath == "" || *handoffPath == "" {
		return errors.New("produce requires -spec, -key, -trust, -receipt, and -handoff")
	}
	specData, err := readBounded(*specPath, modelacquisition.MaxReceiptBytes)
	if err != nil {
		return err
	}
	spec, err := modelacquisition.ParseSpec(specData)
	if err != nil {
		return err
	}
	// Local paths are resolved relative to the spec, never the caller's working
	// directory. They remain confined to Spec and are not emitted downstream.
	for i := range spec.Artifacts {
		if !filepath.IsAbs(spec.Artifacts[i].Path) {
			spec.Artifacts[i].Path = filepath.Join(filepath.Dir(*specPath), spec.Artifacts[i].Path)
		}
	}
	privateKey, err := readPrivateKey(*keyPath)
	if err != nil {
		return err
	}
	trustData, err := readBounded(*trustPath, modelacquisition.MaxReceiptBytes)
	if err != nil {
		return err
	}
	store, err := modelacquisition.ParseTrustStore(trustData)
	if err != nil {
		return err
	}
	envelope, err := modelacquisition.Produce(context.Background(), *spec, privateKey, modelacquisition.ProduceOptions{BufferSize: *buffer})
	if err != nil {
		return err
	}
	anchor, err := selectedAnchor(store, envelope.Signature.KeyID)
	if err != nil {
		return err
	}
	at, err := verificationTime(*atFlag)
	if err != nil {
		return err
	}
	handoff, err := modelacquisition.BuildHandoff(*envelope, anchor, privateKey, at)
	if err != nil {
		return err
	}
	receiptData, err := modelacquisition.MarshalReceipt(*envelope)
	if err != nil {
		return err
	}
	handoffData, err := modelacquisition.MarshalHandoff(*handoff)
	if err != nil {
		return err
	}
	if *receiptPath == "-" && *handoffPath == "-" {
		return errors.New("receipt and handoff cannot both use stdout")
	}
	if err := writeOutput(*receiptPath, receiptData); err != nil {
		return err
	}
	return writeOutput(*handoffPath, handoffData)
}

func loadReceiptAndTrust(receiptPath, trustPath string) (*modelacquisition.Envelope, *modelacquisition.TrustStore, error) {
	receiptData, err := readBounded(receiptPath, modelacquisition.MaxReceiptBytes)
	if err != nil {
		return nil, nil, err
	}
	envelope, err := modelacquisition.ParseEnvelope(receiptData)
	if err != nil {
		return nil, nil, err
	}
	trustData, err := readBounded(trustPath, modelacquisition.MaxReceiptBytes)
	if err != nil {
		return nil, nil, err
	}
	store, err := modelacquisition.ParseTrustStore(trustData)
	if err != nil {
		return nil, nil, err
	}
	return envelope, store, nil
}

func runVerify(args []string) error {
	flags := flag.NewFlagSet("verify", flag.ContinueOnError)
	receiptPath := flags.String("receipt", "", "signed acquisition receipt")
	trustPath := flags.String("trust", "", "pinned trust store JSON")
	atFlag := flags.String("at", "", "verification time (RFC3339); default now")
	observed := flags.String("observed-sha256", "", "independently observed weights SHA-256")
	sourceRepository := flags.String("source-repository", "", "expected source repository assertion")
	sourceRevision := flags.String("source-revision", "", "expected source revision assertion")
	outPath := flags.String("out", "-", "verification output path, or -")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *receiptPath == "" || *trustPath == "" {
		return errors.New("verify requires -receipt and -trust")
	}
	envelope, store, err := loadReceiptAndTrust(*receiptPath, *trustPath)
	if err != nil {
		return err
	}
	at, err := verificationTime(*atFlag)
	if err != nil {
		return err
	}
	result, err := modelacquisition.VerifyEnvelope(*envelope, store.Keys, at, modelacquisition.Observation{
		ArtifactSHA256: *observed, SourceRepository: *sourceRepository, SourceRevision: *sourceRevision,
	})
	if err != nil {
		return err
	}
	data, err := json.Marshal(result)
	if err != nil {
		return err
	}
	if err := writeOutput(*outPath, data); err != nil {
		return err
	}
	if !result.Accepted {
		return errors.New("model acquisition receipt was not accepted")
	}
	return nil
}

func runAPI(args []string) error {
	flags := flag.NewFlagSet("api", flag.ContinueOnError)
	handoffPath := flags.String("handoff", "", "verified Hydraulics handoff")
	trustPath := flags.String("trust", "", "pinned trust store JSON")
	atFlag := flags.String("at", "", "verification time (RFC3339); default now")
	outPath := flags.String("out", "-", "API request output path, or -")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *handoffPath == "" || *trustPath == "" {
		return errors.New("api requires -handoff and -trust")
	}
	data, err := readBounded(*handoffPath, modelacquisition.MaxHandoffBytes)
	if err != nil {
		return err
	}
	handoff, err := modelacquisition.ParseHandoff(data)
	if err != nil {
		return err
	}
	if handoff.APIRequest == nil {
		return errors.New("incomplete acquisition has no API registration request")
	}
	trustData, err := readBounded(*trustPath, modelacquisition.MaxReceiptBytes)
	if err != nil {
		return err
	}
	store, err := modelacquisition.ParseTrustStore(trustData)
	if err != nil {
		return err
	}
	at, err := verificationTime(*atFlag)
	if err != nil {
		return err
	}
	verification, err := modelacquisition.VerifyEnvelope(handoff.Receipt, store.Keys, at, modelacquisition.Observation{})
	if err != nil {
		return err
	}
	if !verification.Accepted {
		return errors.New("receipt is not currently trusted")
	}
	anchor, err := selectedAnchor(store, handoff.Receipt.Signature.KeyID)
	if err != nil {
		return err
	}
	if err := modelacquisition.VerifyAPIRequest(handoff.Receipt, *handoff.APIRequest, anchor); err != nil {
		return err
	}
	requestData, err := modelacquisition.MarshalAPIRequest(*handoff.APIRequest)
	if err != nil {
		return err
	}
	return writeOutput(*outPath, requestData)
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: chalk-model-acquisition produce|verify|api [flags]")
	}
	switch args[0] {
	case "produce":
		return runProduce(args[1:])
	case "verify":
		return runVerify(args[1:])
	case "api":
		return runAPI(args[1:])
	default:
		return fmt.Errorf("unknown command %q", args[0])
	}
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "chalk-model-acquisition:", err)
		os.Exit(1)
	}
}
