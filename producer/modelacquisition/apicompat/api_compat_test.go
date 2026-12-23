// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

// Package apicompat runs against the real api#441 implementation through the
// model-acquisition-api-compat Make target and a temporary Go workspace.
package apicompat

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"os"
	"testing"
	"time"

	federationv1 "github.com/crashappsec/api/gen/api/v1/federation"
	federation "github.com/crashappsec/api/internal/services/federation"
	chalk "github.com/crashappsec/chalk/producer/modelacquisition"
	"google.golang.org/protobuf/encoding/protojson"
)

func TestCommittedKeyAndSignatureRoundtripWithRealAPI(t *testing.T) {
	trustData, err := os.ReadFile("../testdata/trust.json")
	if err != nil {
		t.Fatal(err)
	}
	store, err := chalk.ParseTrustStore(trustData)
	if err != nil {
		t.Fatal(err)
	}
	if len(store.Keys) != 1 {
		t.Fatalf("got %d trust keys, want one", len(store.Keys))
	}
	anchor := store.Keys[0]
	publicKeyBytes, err := base64.StdEncoding.Strict().DecodeString(anchor.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	publicKey := ed25519.PublicKey(publicKeyBytes)
	realKeyID := federation.FederationKeyID(publicKey, federationv1.FederationKeyPurpose_FEDERATION_KEY_PURPOSE_MODEL)
	if realKeyID != chalk.FederationKeyID(publicKey) || realKeyID != anchor.KeyID {
		t.Fatalf("real API key ID %s does not match Chalk %s or trust %s", realKeyID, chalk.FederationKeyID(publicKey), anchor.KeyID)
	}

	receiptData, err := os.ReadFile("../testdata/valid.receipt.json")
	if err != nil {
		t.Fatal(err)
	}
	envelope, err := chalk.ParseEnvelope(receiptData)
	if err != nil {
		t.Fatal(err)
	}
	if envelope.Signature.KeyID != realKeyID {
		t.Fatalf("receipt signer %s does not resolve to real API key %s", envelope.Signature.KeyID, realKeyID)
	}
	verified, err := chalk.VerifyEnvelope(*envelope, store.Keys, envelope.Payload.IssuedAt.Add(time.Minute), chalk.Observation{})
	if err != nil || !verified.Accepted || verified.Signature != chalk.StateValid || verified.Key != chalk.StateValid {
		t.Fatalf("Chalk signature/key resolution failed: %+v, %v", verified, err)
	}

	requestData, err := os.ReadFile("../testdata/api-request.json")
	if err != nil {
		t.Fatal(err)
	}
	chalkRequest, err := chalk.ParseAPIRequest(requestData)
	if err != nil {
		t.Fatal(err)
	}
	protoRequest := &federationv1.RegisterModelStatementRequest{}
	if err := protojson.Unmarshal(requestData, protoRequest); err != nil {
		t.Fatal(err)
	}
	if protoRequest.Statement.SignerKeyId != realKeyID {
		t.Fatalf("API statement signer %s does not resolve to real API key %s", protoRequest.Statement.SignerKeyId, realKeyID)
	}
	realSigningBytes, err := federation.ModelSigningBytes(envelope.Payload.DestinationTenant, protoRequest.Statement)
	if err != nil {
		t.Fatal(err)
	}
	chalkSigningBytes, err := chalk.APISigningBytes(envelope.Payload.DestinationTenant, chalkRequest.Statement)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(realSigningBytes, chalkSigningBytes) {
		t.Fatalf("API signing bytes differ\nreal: %s\nChalk: %s", realSigningBytes, chalkSigningBytes)
	}
	if !ed25519.Verify(publicKey, realSigningBytes, protoRequest.Statement.Signature) ||
		!ed25519.Verify(publicKey, chalkSigningBytes, chalkRequest.Statement.Signature) {
		t.Fatal("committed API signature failed real signing-byte verification")
	}
	if err := chalk.VerifyAPIRequest(*envelope, *chalkRequest, anchor); err != nil {
		t.Fatal(err)
	}
}
