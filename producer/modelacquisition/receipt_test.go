// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

var (
	fixtureIssued  = time.Date(2026, 2, 3, 4, 5, 6, 0, time.UTC)
	fixtureExpires = fixtureIssued.Add(time.Hour)
	fixtureKey     = ed25519.NewKeyFromSeed(bytes.Repeat([]byte{0x42}, ed25519.SeedSize))
)

func fixtureSpec(t *testing.T) Spec {
	t.Helper()
	root := filepath.Join("testdata", "model")
	artifacts := []ArtifactSpec{
		{Name: "weights.safetensors", Role: RoleWeights, Path: filepath.Join(root, "weights.safetensors"), Format: "safetensors"},
		{Name: "config.json", Role: RoleConfig, Path: filepath.Join(root, "config.json"), Format: "json"},
		{Name: "tokenizer.json", Role: RoleTokenizer, Path: filepath.Join(root, "tokenizer.json"), Format: "json"},
		{Name: "processor.json", Role: RoleProcessor, Path: filepath.Join(root, "processor.json"), Format: "json"},
		{Name: "generation_config.json", Role: RoleComponent, Path: filepath.Join(root, "generation_config.json"), Format: "json"},
	}
	for i := range artifacts {
		data, err := os.ReadFile(artifacts[i].Path)
		if err != nil {
			t.Fatal(err)
		}
		digest := sha256.Sum256(data)
		artifacts[i].ExpectedSHA256 = hex.EncodeToString(digest[:])
		size := int64(len(data))
		artifacts[i].ExpectedSize = &size
	}
	return Spec{
		OriginTenant: "origin-fixture", DestinationTenant: "destination-fixture", Publisher: "fixture-model-publisher",
		Model: ModelIdentity{
			Name: "crashoverride/fixture-transformer", Version: "1.0.0-fixture",
			URI: "hf://fixtures/crashoverride/fixture-transformer", Format: "safetensors",
		},
		Source: SourceAssertion{
			Repository: "https://models.example.test/crashoverride/fixture-transformer",
			Revision:   strings.Repeat("a", 40),
		},
		Artifacts: artifacts, IssuedAt: fixtureIssued, ExpiresAt: fixtureExpires,
		Caller: &CallerInformation{
			Model: "caller/unresolved-model", SourceRepository: "https://caller.invalid/not-authoritative",
			SourceRevision: strings.Repeat("f", 40),
		},
	}
}

func fixtureAnchor() TrustAnchor {
	return TrustAnchor{
		KeyID:        FederationKeyID(fixtureKey.Public().(ed25519.PublicKey)),
		PublicKey:    EncodePublicKey(fixtureKey.Public().(ed25519.PublicKey)),
		OriginTenant: "origin-fixture", DestinationTenant: "destination-fixture", Publisher: "fixture-model-publisher",
		NotBefore: fixtureIssued.Add(-time.Minute), ExpiresAt: fixtureIssued.Add(24 * time.Hour),
		Revocation: RevocationMetadata{
			State: "not_revoked", ObservedAt: fixtureIssued, ReceiptRef: "fixture://federation/key-revision/1",
		},
	}
}

func produceFixture(t *testing.T) Envelope {
	t.Helper()
	envelope, err := Produce(context.Background(), fixtureSpec(t), fixtureKey, ProduceOptions{BufferSize: MinBuffer})
	if err != nil {
		t.Fatal(err)
	}
	return *envelope
}

func observationFor(envelope Envelope) Observation {
	weights, ok := weightsArtifact(envelope.Payload)
	if !ok {
		panic("fixture has no weights")
	}
	return Observation{
		ArtifactSHA256: weights.SHA256, SourceRepository: envelope.Payload.Source.Repository,
		SourceRevision: envelope.Payload.Source.Revision,
	}
}

func cloneEnvelope(t *testing.T, envelope Envelope) Envelope {
	t.Helper()
	data, err := MarshalReceipt(envelope)
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := ParseEnvelope(data)
	if err != nil {
		t.Fatal(err)
	}
	return *parsed
}

func TestSafeTensorsFixtureIsReal(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("testdata", "model", "weights.safetensors"))
	if err != nil {
		t.Fatal(err)
	}
	if len(data) < 12 {
		t.Fatal("short SafeTensors fixture")
	}
	headerSize := binary.LittleEndian.Uint64(data[:8])
	if headerSize == 0 || int(headerSize)+12 != len(data) {
		t.Fatalf("unexpected SafeTensors header/tensor boundary: header=%d file=%d", headerSize, len(data))
	}
	var header struct {
		Weight struct {
			DType       string `json:"dtype"`
			Shape       []int  `json:"shape"`
			DataOffsets []int  `json:"data_offsets"`
		} `json:"weight"`
	}
	if err := json.Unmarshal(data[8:8+headerSize], &header); err != nil {
		t.Fatal(err)
	}
	if header.Weight.DType != "F32" || !reflect.DeepEqual(header.Weight.Shape, []int{1}) ||
		!reflect.DeepEqual(header.Weight.DataOffsets, []int{0, 4}) {
		t.Fatalf("invalid SafeTensors tensor declaration: %+v", header.Weight)
	}
	value := math.Float32frombits(binary.LittleEndian.Uint32(data[len(data)-4:]))
	if value != 1.25 {
		t.Fatalf("unexpected tensor value %v", value)
	}
}

func TestMultiComponentReceiptAndProofBoundaries(t *testing.T) {
	envelope := produceFixture(t)
	if envelope.Payload.Coverage.State != CoverageComplete || envelope.Payload.Coverage.Expected != 5 ||
		envelope.Payload.Coverage.Observed != 5 || envelope.Payload.Coverage.Verified != 5 {
		t.Fatalf("unexpected complete coverage: %+v", envelope.Payload.Coverage)
	}
	if len(envelope.Payload.Coverage.Roles) != 5 {
		t.Fatalf("all five roles must be explicit: %+v", envelope.Payload.Coverage.Roles)
	}
	verification, err := VerifyEnvelope(envelope, []TrustAnchor{fixtureAnchor()}, fixtureIssued.Add(time.Minute), observationFor(envelope))
	if err != nil {
		t.Fatal(err)
	}
	if !verification.Accepted || !verification.ReceiptTrusted || verification.Signature != StateValid ||
		verification.ArtifactDigest != StateValid || verification.SourceAssertion != StateValid {
		t.Fatalf("valid receipt was not accepted: %+v", verification)
	}
	if verification.SourceRevision != StateUnknown || verification.License != StateUnknown ||
		verification.TrainingProvenance != StateUnknown || verification.SafetyOrQuality != StateUnknown ||
		verification.ProviderDataUse != StateUnknown || verification.CurrentRevocation != StateUnknown {
		t.Fatalf("hash/signature match promoted an unsupported claim: %+v", verification)
	}
	if envelope.Payload.Coverage.OutsideDeclaredSet != StateUnknown {
		t.Fatal("complete declared set must not imply global model completeness")
	}

	wire, err := MarshalReceipt(envelope)
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"FixtureTransformer", "WordLevel", "FixtureProcessor", "caller.invalid"} {
		if bytes.Contains(wire, []byte(forbidden)) && forbidden != "caller.invalid" {
			t.Fatalf("receipt contains raw model/config content %q", forbidden)
		}
	}
	if bytes.Contains(wire, []byte(filepath.Join("testdata", "model"))) {
		t.Fatal("receipt leaked a producer filesystem path")
	}

	// Caller data is explicitly unsigned and cannot override the independently
	// signed source assertion used by verification.
	callerChanged := cloneEnvelope(t, envelope)
	callerChanged.Caller.SourceRepository = "https://attacker.invalid/still-informational"
	callerVerification, err := VerifyEnvelope(callerChanged, []TrustAnchor{fixtureAnchor()}, fixtureIssued.Add(time.Minute), observationFor(envelope))
	if err != nil {
		t.Fatal(err)
	}
	if !callerVerification.Accepted || callerVerification.SourceAssertion != StateValid {
		t.Fatalf("unsigned caller data affected signed verification: %+v", callerVerification)
	}
}

func TestWrongHashSourceSignatureExpiryAndRevocation(t *testing.T) {
	envelope := produceFixture(t)
	observation := observationFor(envelope)

	wrongHash := observation
	wrongHash.ArtifactSHA256 = strings.Repeat("0", 64)
	result, err := VerifyEnvelope(envelope, []TrustAnchor{fixtureAnchor()}, fixtureIssued.Add(time.Minute), wrongHash)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || !result.ReceiptTrusted || result.ArtifactDigest != StateMismatch || result.SourceAssertion != StateValid {
		t.Fatalf("wrong hash boundary failed: %+v", result)
	}

	wrongSource := observation
	wrongSource.SourceRevision = strings.Repeat("b", 40)
	result, err = VerifyEnvelope(envelope, []TrustAnchor{fixtureAnchor()}, fixtureIssued.Add(time.Minute), wrongSource)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || !result.ReceiptTrusted || result.SourceAssertion != StateMismatch || result.ArtifactDigest != StateValid {
		t.Fatalf("wrong source boundary failed: %+v", result)
	}

	wrongSignature := cloneEnvelope(t, envelope)
	signature, _ := base64.StdEncoding.DecodeString(wrongSignature.Signature.Value)
	signature[0] ^= 0x80
	wrongSignature.Signature.Value = base64.StdEncoding.EncodeToString(signature)
	result, err = VerifyEnvelope(wrongSignature, []TrustAnchor{fixtureAnchor()}, fixtureIssued.Add(time.Minute), observation)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || result.ReceiptTrusted || result.Signature != StateInvalid || result.ArtifactDigest != StateValid {
		t.Fatalf("wrong signature boundary failed: %+v", result)
	}
	if _, err := BuildHandoff(wrongSignature, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute)); err == nil {
		t.Fatal("invalid signature reached Hydraulics handoff")
	}

	result, err = VerifyEnvelope(envelope, []TrustAnchor{fixtureAnchor()}, fixtureExpires, observation)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || result.Freshness != StateStale || result.Signature != StateValid {
		t.Fatalf("expiry boundary failed: %+v", result)
	}

	revoked := fixtureAnchor()
	revokedAt := fixtureIssued.Add(30 * time.Minute)
	revoked.Revocation.State = "revoked"
	revoked.Revocation.RevokedAt = &revokedAt
	revoked.Revocation.ReceiptRef = "fixture://federation/revocation/2"
	result, err = VerifyEnvelope(envelope, []TrustAnchor{revoked}, fixtureIssued.Add(time.Minute), observation)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || result.Key != StateRevoked || result.CurrentRevocation != StateUnknown || result.Signature != StateValid {
		t.Fatalf("revocation boundary failed: %+v", result)
	}

	wrongSubject := fixtureAnchor()
	wrongSubject.Publisher = "another-publisher"
	result, err = VerifyEnvelope(envelope, []TrustAnchor{wrongSubject}, fixtureIssued.Add(time.Minute), observation)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || result.Key != StateUnanchored || result.Signature != StateValid {
		t.Fatalf("publisher binding boundary failed: %+v", result)
	}
	wrongDestination := fixtureAnchor()
	wrongDestination.DestinationTenant = "another-destination"
	result, err = VerifyEnvelope(envelope, []TrustAnchor{wrongDestination}, fixtureIssued.Add(time.Minute), observation)
	if err != nil {
		t.Fatal(err)
	}
	if result.Accepted || result.Key != StateUnanchored || result.Signature != StateValid {
		t.Fatalf("destination binding boundary failed: %+v", result)
	}
}

func TestIncompleteAcquisitionIsSignedAndWithheldFromAPI(t *testing.T) {
	spec := fixtureSpec(t)
	spec.Artifacts[2].Path = filepath.Join(t.TempDir(), "missing-tokenizer.json")
	envelope, err := Produce(context.Background(), spec, fixtureKey, ProduceOptions{BufferSize: MinBuffer})
	if err != nil {
		t.Fatal(err)
	}
	if envelope.Payload.Coverage.State != CoverageIncomplete || envelope.Payload.Coverage.Expected != 5 ||
		envelope.Payload.Coverage.Observed != 4 || envelope.Payload.Coverage.Verified != 4 ||
		len(envelope.Payload.Coverage.Gaps) != 1 || envelope.Payload.Coverage.Gaps[0].Reason != "open_failed" {
		t.Fatalf("incomplete coverage was not preserved: %+v", envelope.Payload.Coverage)
	}
	verification, err := VerifyEnvelope(*envelope, []TrustAnchor{fixtureAnchor()}, fixtureIssued.Add(time.Minute), Observation{})
	if err != nil {
		t.Fatal(err)
	}
	if verification.Signature != StateValid || verification.Key != StateValid || verification.ComponentCoverage != StateIncomplete || verification.Accepted {
		t.Fatalf("incomplete receipt verification is ambiguous: %+v", verification)
	}
	handoff, err := BuildHandoff(*envelope, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if handoff.APIState != "withheld_incomplete" || handoff.APIRequest != nil {
		t.Fatalf("incomplete acquisition produced API registration: %+v", handoff)
	}
	if _, err := newAPIRequest(*envelope, fixtureKey); err == nil {
		t.Fatal("incomplete acquisition produced a direct API statement")
	}

	mismatchSpec := fixtureSpec(t)
	mismatchSpec.Artifacts[0].ExpectedSHA256 = strings.Repeat("0", 64)
	mismatch, err := Produce(context.Background(), mismatchSpec, fixtureKey, ProduceOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if mismatch.Payload.Coverage.State != CoverageIncomplete || len(mismatch.Payload.Coverage.Gaps) != 1 ||
		mismatch.Payload.Coverage.Gaps[0].Reason != "digest_mismatch" {
		t.Fatalf("acquisition digest mismatch was not explicit: %+v", mismatch.Payload.Coverage)
	}
}

type recordingPublisher struct {
	bodies [][]byte
	fail   int
}

func (p *recordingPublisher) PublishHandoff(_ context.Context, body []byte) error {
	p.bodies = append(p.bodies, append([]byte(nil), body...))
	if p.fail > 0 {
		p.fail--
		return errors.New("uncertain transport outcome")
	}
	return nil
}

func TestDeterministicRetryAndNoRawBytesInHandoff(t *testing.T) {
	first := produceFixture(t)
	second := produceFixture(t)
	firstWire, err := MarshalReceipt(first)
	if err != nil {
		t.Fatal(err)
	}
	secondWire, err := MarshalReceipt(second)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(firstWire, secondWire) || first.ReceiptID != second.ReceiptID {
		t.Fatal("identical acquisition retry changed receipt bytes or identity")
	}
	firstHandoff, err := BuildHandoff(first, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	secondHandoff, err := BuildHandoff(second, fixtureAnchor(), fixtureKey, fixtureIssued.Add(2*time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	firstBody, _ := MarshalHandoff(*firstHandoff)
	secondBody, _ := MarshalHandoff(*secondHandoff)
	if !bytes.Equal(firstBody, secondBody) || firstHandoff.APIRequest.Mutation.IdempotencyKey != first.ReceiptID {
		t.Fatal("retry changed handoff bytes or idempotency identity")
	}
	if err := VerifyAPIRequest(first, *firstHandoff.APIRequest, fixtureAnchor()); err != nil {
		t.Fatal(err)
	}
	apiWire, err := MarshalAPIRequest(*firstHandoff.APIRequest)
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"caller.invalid", "caller/unresolved-model", "weights.safetensors", "FixtureTransformer", "WordLevel"} {
		if bytes.Contains(apiWire, []byte(forbidden)) {
			t.Fatalf("API request contains informational/raw data %q", forbidden)
		}
	}
	publisher := &recordingPublisher{fail: 1}
	if err := PublishHandoff(context.Background(), publisher, *firstHandoff); err == nil {
		t.Fatal("expected injected transport failure")
	}
	if err := PublishHandoff(context.Background(), publisher, *secondHandoff); err != nil {
		t.Fatal(err)
	}
	if len(publisher.bodies) != 2 || !bytes.Equal(publisher.bodies[0], publisher.bodies[1]) {
		t.Fatal("uncertain retry did not republish identical bytes")
	}

	wrongAPISignature := *firstHandoff.APIRequest
	wrongAPISignature.Statement.Signature = append([]byte(nil), wrongAPISignature.Statement.Signature...)
	wrongAPISignature.Statement.Signature[0] ^= 1
	if err := VerifyAPIRequest(first, wrongAPISignature, fixtureAnchor()); err == nil {
		t.Fatal("wrong API statement signature was accepted")
	}
}

func TestMaximumShapeAndStrictParsing(t *testing.T) {
	spec := fixtureSpec(t)
	spec.Artifacts = make([]ArtifactSpec, 0, MaxArtifacts)
	path := filepath.Join("testdata", "model", "weights.safetensors")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(data)
	for i := 0; i < MaxArtifacts; i++ {
		role := RoleComponent
		if i == 0 {
			role = RoleWeights
		}
		name := strings.Repeat(string(rune('a'+i%20)), 220) + string(rune('a'+i/20)) + ".bin"
		spec.Artifacts = append(spec.Artifacts, ArtifactSpec{
			Name: name, Role: role, Path: path, Format: "safetensors", ExpectedSHA256: hex.EncodeToString(digest[:]),
		})
	}
	envelope, err := Produce(context.Background(), spec, fixtureKey, ProduceOptions{BufferSize: MinBuffer})
	if err != nil {
		t.Fatal(err)
	}
	wire, err := MarshalReceipt(*envelope)
	if err != nil {
		t.Fatal(err)
	}
	handoff, err := BuildHandoff(*envelope, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	handoffWire, err := MarshalHandoff(*handoff)
	if err != nil {
		t.Fatal(err)
	}
	if len(wire) > MaxReceiptBytes || len(handoffWire) > MaxHandoffBytes {
		t.Fatalf("maximum shape escaped bounds: receipt=%d handoff=%d", len(wire), len(handoffWire))
	}
	t.Logf("maximum shape sizes: receipt=%d handoff=%d", len(wire), len(handoffWire))

	var object map[string]any
	if err := json.Unmarshal(wire, &object); err != nil {
		t.Fatal(err)
	}
	object["unexpected"] = true
	unknown, _ := json.Marshal(object)
	if _, err := ParseEnvelope(unknown); err == nil {
		t.Fatal("unknown strict receipt field was accepted")
	}
}

func TestFederationKeyIDMatchesPinnedAPIVector(t *testing.T) {
	publicKey := fixtureKey.Public().(ed25519.PublicKey)
	const expected = "fek_09fc0b640edba689113eec7bf8f8"
	if actual := FederationKeyID(publicKey); actual != expected {
		t.Fatalf("MODEL-purpose key ID differs from api#441 vector: got %s want %s", actual, expected)
	}
	envelope := produceFixture(t)
	anchor := fixtureAnchor()
	if envelope.Signature.KeyID != expected || anchor.KeyID != expected {
		t.Fatal("receipt and trust anchor did not resolve the pinned API key identity")
	}
	result, err := VerifyEnvelope(envelope, []TrustAnchor{anchor}, fixtureIssued.Add(time.Minute), observationFor(envelope))
	if err != nil || !result.Accepted || result.Signature != StateValid {
		t.Fatalf("pinned key/signature roundtrip failed: %+v, %v", result, err)
	}
	handoff, err := BuildHandoff(envelope, anchor, fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if handoff.APIRequest.Statement.SignerKeyID != expected {
		t.Fatal("API statement resolved a different signer key")
	}
	if err := VerifyAPIRequest(envelope, *handoff.APIRequest, anchor); err != nil {
		t.Fatal(err)
	}
}

func TestCallerHintsAreValidatedAndNeverInHandoff(t *testing.T) {
	firstSpec := fixtureSpec(t)
	secondSpec := fixtureSpec(t)
	secondSpec.Caller = &CallerInformation{
		Model:            "caller/a-different-unresolved-model",
		SourceRepository: "https://caller.example.test/different",
		SourceRevision:   strings.Repeat("e", 40),
	}
	first, err := Produce(context.Background(), firstSpec, fixtureKey, ProduceOptions{BufferSize: MinBuffer})
	if err != nil {
		t.Fatal(err)
	}
	second, err := Produce(context.Background(), secondSpec, fixtureKey, ProduceOptions{BufferSize: MinBuffer})
	if err != nil {
		t.Fatal(err)
	}
	if first.ReceiptID != second.ReceiptID || first.Signature.Value != second.Signature.Value {
		t.Fatal("unsigned caller hints changed standalone receipt identity or signature")
	}
	firstReceipt, _ := MarshalReceipt(*first)
	secondReceipt, _ := MarshalReceipt(*second)
	if bytes.Equal(firstReceipt, secondReceipt) {
		t.Fatal("test requires different standalone caller hint bytes")
	}
	firstHandoff, err := BuildHandoff(*first, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	secondHandoff, err := BuildHandoff(*second, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if first.Caller == nil || second.Caller == nil {
		t.Fatal("BuildHandoff mutated the standalone input receipt")
	}
	if firstHandoff.Receipt.Caller != nil || secondHandoff.Receipt.Caller != nil {
		t.Fatal("caller hints reached a handoff")
	}
	firstBody, err := MarshalHandoff(*firstHandoff)
	if err != nil {
		t.Fatal(err)
	}
	secondBody, err := MarshalHandoff(*secondHandoff)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(firstBody, secondBody) || firstHandoff.SourceID != secondHandoff.SourceID ||
		firstHandoff.APIRequest.Mutation.IdempotencyKey != secondHandoff.APIRequest.Mutation.IdempotencyKey {
		t.Fatal("caller hints changed handoff bytes or retry identity")
	}
	for _, secretHint := range []string{"caller.invalid", "caller.example.test", "a-different-unresolved-model"} {
		if bytes.Contains(firstBody, []byte(secretHint)) {
			t.Fatalf("handoff leaked caller hint %q", secretHint)
		}
	}
	withCaller := *firstHandoff
	withCaller.Receipt.Caller = first.Caller
	if _, err := MarshalHandoff(withCaller); err == nil {
		t.Fatal("validateHandoff accepted non-nil caller hints")
	}
	var object map[string]any
	if err := json.Unmarshal(firstBody, &object); err != nil {
		t.Fatal(err)
	}
	object["receipt"].(map[string]any)["caller"] = map[string]any{"model": "untrusted"}
	withCallerWire, _ := json.Marshal(object)
	if _, err := ParseHandoff(withCallerWire); err == nil {
		t.Fatal("strict handoff parser accepted caller hints")
	}

	for _, repository := range []string{
		"https://user:secret@example.test/model",
		"https://example.test/model?token=secret",
		"https://example.test/model#secret",
		"file:///tmp/private-model",
		"/tmp/private-model",
		`C:\\private\\model`,
	} {
		spec := fixtureSpec(t)
		spec.Caller.SourceRepository = repository
		if _, err := Produce(context.Background(), spec, fixtureKey, ProduceOptions{}); err == nil {
			t.Fatalf("credential-bearing/local caller repository was accepted: %q", repository)
		}
	}
}

func TestHandoffValidatedBytesAreReusedAndMutationSafe(t *testing.T) {
	envelope := produceFixture(t)
	before := handoffJSONMarshalCalls.Load()
	handoff, err := BuildHandoff(envelope, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if calls := handoffJSONMarshalCalls.Load() - before; calls != 1 {
		t.Fatalf("BuildHandoff performed %d JSON encodes, want exactly one", calls)
	}
	expected, err := MarshalHandoff(*handoff)
	if err != nil {
		t.Fatal(err)
	}
	publisher := &recordingPublisher{}
	for i := 0; i < 4; i++ {
		actual, err := MarshalHandoff(*handoff)
		if err != nil || !bytes.Equal(actual, expected) {
			t.Fatalf("cached CLI marshal changed bytes: %v", err)
		}
		if err := PublishHandoff(context.Background(), publisher, *handoff); err != nil {
			t.Fatal(err)
		}
	}
	if calls := handoffJSONMarshalCalls.Load() - before; calls != 1 {
		t.Fatalf("cached CLI/publish retries performed %d total JSON encodes", calls)
	}
	if len(publisher.bodies) != 4 {
		t.Fatal("missing publish attempts")
	}
	for _, body := range publisher.bodies {
		if !bytes.Equal(body, expected) {
			t.Fatal("publish retry changed deterministic bytes")
		}
	}

	parsed, err := ParseHandoff(expected)
	if err != nil {
		t.Fatal(err)
	}
	if calls := handoffJSONMarshalCalls.Load() - before; calls != 2 {
		t.Fatalf("ParseHandoff should canonicalize once, got %d total encodes", calls)
	}
	if _, err := MarshalHandoff(*parsed); err != nil {
		t.Fatal(err)
	}
	if calls := handoffJSONMarshalCalls.Load() - before; calls != 2 {
		t.Fatal("parsed handoff did not reuse its validated canonical bytes")
	}

	mutated := *handoff
	mutated.Signer.Revocation.ReceiptRef = "fixture://federation/key-revision/changed"
	mutatedWire, err := MarshalHandoff(mutated)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Equal(mutatedWire, expected) || !bytes.Contains(mutatedWire, []byte("key-revision/changed")) {
		t.Fatal("mutation emitted stale cached bytes")
	}
	if calls := handoffJSONMarshalCalls.Load() - before; calls != 3 {
		t.Fatal("valid mutation did not trigger exactly one re-encode")
	}
}

func TestAPIProtoJSONEscapingCompatibility(t *testing.T) {
	statement := APIStatement{
		OriginTenant: "origin<&>", Publisher: "publisher<&>", ArtifactSHA256: strings.Repeat("0", 64),
		SourceRepository: "https://models.example.test/a&b", SourceRevision: strings.Repeat("a", 40),
		Format: "safetensors", ComponentDigests: []string{strings.Repeat("0", 64)},
		SignerKeyID: FederationKeyID(fixtureKey.Public().(ed25519.PublicKey)), ExpiresAt: fixtureExpires,
	}
	signed, err := APISigningBytes("destination<&>", statement)
	if err != nil {
		t.Fatal(err)
	}
	// The inner protojson stage leaves HTML characters unescaped; api#441's
	// outer encoding/json signedPayload wrapper applies these canonical escapes.
	for _, escaped := range []string{`"originTenant":"origin\u003c\u0026\u003e"`, `"origin_tenant":"origin\u003c\u0026\u003e"`, `"sourceRepository":"https://models.example.test/a\u0026b"`} {
		if !bytes.Contains(signed, []byte(escaped)) {
			t.Fatalf("API signing bytes lack protojson wrapper escape %q: %s", escaped, signed)
		}
	}
	for _, test := range []struct {
		nanos    int
		expected string
	}{
		{0, `"expiresAt":"2026-02-03T05:05:06Z"`},
		{1_000_000, `"expiresAt":"2026-02-03T05:05:06.001Z"`},
		{1_000, `"expiresAt":"2026-02-03T05:05:06.000001Z"`},
		{100, `"expiresAt":"2026-02-03T05:05:06.000000100Z"`},
		{1, `"expiresAt":"2026-02-03T05:05:06.000000001Z"`},
	} {
		statement.ExpiresAt = fixtureExpires.Add(time.Duration(test.nanos))
		signed, err = APISigningBytes("destination<&>", statement)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Contains(signed, []byte(test.expected)) {
			t.Fatalf("API timestamp mismatch for %d ns: %s", test.nanos, signed)
		}
	}
	statement.OriginTenant = "origin\u2028separator"
	if _, err := APISigningBytes("destination", statement); err == nil {
		t.Fatal("non-canonical Unicode separator was accepted")
	}
}

func TestCommittedRepresentativeFixtures(t *testing.T) {
	envelope := produceFixture(t)
	receiptWire, err := MarshalReceipt(envelope)
	if err != nil {
		t.Fatal(err)
	}
	handoff, err := BuildHandoff(envelope, fixtureAnchor(), fixtureKey, fixtureIssued.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	handoffWire, err := MarshalHandoff(*handoff)
	if err != nil {
		t.Fatal(err)
	}
	apiWire, err := MarshalAPIRequest(*handoff.APIRequest)
	if err != nil {
		t.Fatal(err)
	}
	trustWire, err := json.Marshal(TrustStore{Schema: TrustStoreSchema, Keys: []TrustAnchor{fixtureAnchor()}})
	if err != nil {
		t.Fatal(err)
	}
	specWire, err := json.Marshal(fixtureSpec(t))
	if err != nil {
		t.Fatal(err)
	}
	cliSpec := fixtureSpec(t)
	for i := range cliSpec.Artifacts {
		cliSpec.Artifacts[i].Path = filepath.Join("model", filepath.Base(cliSpec.Artifacts[i].Path))
	}
	specWire, err = json.Marshal(cliSpec)
	if err != nil {
		t.Fatal(err)
	}
	fixtures := map[string][]byte{
		"valid.receipt.json": receiptWire, "handoff.json": handoffWire,
		"api-request.json": apiWire, "trust.json": trustWire, "spec.json": specWire,
	}
	for name, expected := range fixtures {
		path := filepath.Join("testdata", name)
		if os.Getenv("UPDATE_MODEL_ACQUISITION_GOLDEN") == "1" {
			if err := os.WriteFile(path, append(expected, '\n'), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		actual, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		actual = bytes.TrimSuffix(actual, []byte("\n"))
		if !bytes.Equal(actual, expected) {
			t.Errorf("%s is stale; run UPDATE_MODEL_ACQUISITION_GOLDEN=1 go test", name)
		}
	}
}
