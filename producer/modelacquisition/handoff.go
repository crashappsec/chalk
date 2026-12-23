// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"sync/atomic"
	"time"
)

// APIMutation and the following API types mirror api#441's protojson wire
// shape without copying generated protobuf code into Chalk.
type APIMutation struct {
	IdempotencyKey string `json:"idempotencyKey"`
}

type APIStatement struct {
	OriginTenant     string    `json:"originTenant"`
	Publisher        string    `json:"publisher"`
	ArtifactSHA256   string    `json:"artifactSha256"`
	SourceRepository string    `json:"sourceRepository"`
	SourceRevision   string    `json:"sourceRevision"`
	Format           string    `json:"format"`
	ComponentDigests []string  `json:"componentDigests,omitempty"`
	SignerKeyID      string    `json:"signerKeyId"`
	Signature        []byte    `json:"signature"`
	ExpiresAt        time.Time `json:"expiresAt"`
}

type APIRequest struct {
	Mutation  APIMutation  `json:"mutation"`
	Statement APIStatement `json:"statement"`
}

// KeyMetadata is the provisioned trust snapshot accompanying a handoff. It is
// not a substitute for destination-side key pinning or online revocation.
type KeyMetadata struct {
	KeyID             string             `json:"key_id"`
	OriginTenant      string             `json:"origin_tenant"`
	DestinationTenant string             `json:"destination_tenant"`
	Publisher         string             `json:"publisher"`
	NotBefore         time.Time          `json:"not_before"`
	ExpiresAt         time.Time          `json:"expires_at"`
	Revocation        RevocationMetadata `json:"revocation"`
}

// Handoff is the sole Hydraulics payload. APIRequest is nil for incomplete
// acquisition, so no partial statement can accidentally be registered.
type Handoff struct {
	Schema     string      `json:"schema"`
	SourceID   string      `json:"source_id"`
	ObservedAt time.Time   `json:"observed_at"`
	Receipt    Envelope    `json:"receipt"`
	Signer     KeyMetadata `json:"signer"`
	APIState   string      `json:"api_state"`
	APIRequest *APIRequest `json:"api_request,omitempty"`

	cache *handoffCache
}

type handoffCache struct {
	wire     []byte
	snapshot Handoff
}

var handoffJSONMarshalCalls atomic.Uint64

// apiSigningStatement has the exact field order and omissions of api#441's
// protojson ModelStatement after statementId, createdAt, and signature clear.
type apiSigningStatement struct {
	OriginTenant     string   `json:"originTenant"`
	Publisher        string   `json:"publisher"`
	ArtifactSHA256   string   `json:"artifactSha256"`
	SourceRepository string   `json:"sourceRepository"`
	SourceRevision   string   `json:"sourceRevision"`
	Format           string   `json:"format"`
	ComponentDigests []string `json:"componentDigests,omitempty"`
	SignerKeyID      string   `json:"signerKeyId"`
	ExpiresAt        string   `json:"expiresAt"`
}

func marshalAPIProtoJSON(value any) ([]byte, error) {
	// protobuf's JSON encoder does not HTML-escape <, >, or &, while Go's
	// json.Marshal does. api#441 signs compact protojson, so match that encoder
	// before applying the outer standard-json signedPayload wrapper.
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buffer.Bytes(), []byte{'\n'}), nil
}

func protoJSONTimestamp(value time.Time) string {
	value = value.UTC()
	base := value.Format("2006-01-02T15:04:05")
	nanos := value.Nanosecond()
	switch {
	case nanos == 0:
		return base + "Z"
	case nanos%1_000_000 == 0:
		return fmt.Sprintf("%s.%03dZ", base, nanos/1_000_000)
	case nanos%1_000 == 0:
		return fmt.Sprintf("%s.%06dZ", base, nanos/1_000)
	default:
		return fmt.Sprintf("%s.%09dZ", base, nanos)
	}
}

// APISigningBytes implements crashoverride.federation.model.v1 canonical
// signing bytes for compatibility with RegisterModelStatement in api#441.
func APISigningBytes(destination string, statement APIStatement) ([]byte, error) {
	if err := validateText("origin tenant", statement.OriginTenant, 256); err != nil {
		return nil, err
	}
	if err := validateText("publisher", statement.Publisher, 512); err != nil {
		return nil, err
	}
	if err := validateDigest("API artifact digest", statement.ArtifactSHA256); err != nil {
		return nil, err
	}
	if err := validateSource(SourceAssertion{Repository: statement.SourceRepository, Revision: statement.SourceRevision}); err != nil {
		return nil, err
	}
	if err := validateFormat("API model format", statement.Format); err != nil {
		return nil, err
	}
	if len(statement.ComponentDigests) == 0 || len(statement.ComponentDigests) > MaxArtifacts {
		return nil, fmt.Errorf("API component digest count must be between 1 and %d", MaxArtifacts)
	}
	for _, digest := range statement.ComponentDigests {
		if err := validateDigest("API component digest", digest); err != nil {
			return nil, err
		}
	}
	if statement.ExpiresAt.IsZero() {
		return nil, errors.New("API statement expiry is required")
	}
	if statement.ExpiresAt.Year() < 1 || statement.ExpiresAt.Year() > 9999 {
		return nil, errors.New("API statement expiry is outside the protobuf timestamp range")
	}
	if !strings.HasPrefix(statement.SignerKeyID, "fek_") || len(statement.SignerKeyID) != 32 ||
		validateDigestLike("API signer key identity", strings.TrimPrefix(statement.SignerKeyID, "fek_")) != nil {
		return nil, errors.New("invalid API signer key identity")
	}
	unsigned := apiSigningStatement{
		OriginTenant: statement.OriginTenant, Publisher: statement.Publisher,
		ArtifactSHA256: statement.ArtifactSHA256, SourceRepository: statement.SourceRepository,
		SourceRevision: statement.SourceRevision, Format: statement.Format,
		ComponentDigests: statement.ComponentDigests, SignerKeyID: statement.SignerKeyID,
		ExpiresAt: protoJSONTimestamp(statement.ExpiresAt),
	}
	payload, err := marshalAPIProtoJSON(unsigned)
	if err != nil {
		return nil, err
	}
	return json.Marshal(signedPayload{
		Domain: APISigningDomain, OriginTenant: statement.OriginTenant,
		DestinationTenant: destination, Payload: payload,
	})
}

func newAPIRequest(envelope Envelope, privateKey ed25519.PrivateKey) (*APIRequest, error) {
	if envelope.Payload.Coverage.State != CoverageComplete {
		return nil, errors.New("incomplete acquisition cannot produce an API statement")
	}
	if len(privateKey) != ed25519.PrivateKeySize {
		return nil, errors.New("an Ed25519 private key is required for API signing")
	}
	publicKey := privateKey.Public().(ed25519.PublicKey)
	if FederationKeyID(publicKey) != envelope.Signature.KeyID {
		return nil, errors.New("API signing key does not match acquisition signer")
	}
	weights, ok := weightsArtifact(envelope.Payload)
	if !ok {
		return nil, errors.New("complete acquisition has no unique weights artifact")
	}
	components := make([]string, 0, len(envelope.Payload.Artifacts))
	for _, artifact := range envelope.Payload.Artifacts {
		components = append(components, artifact.SHA256)
	}
	statement := APIStatement{
		OriginTenant: envelope.Payload.OriginTenant, Publisher: envelope.Payload.Publisher,
		ArtifactSHA256: weights.SHA256, SourceRepository: envelope.Payload.Source.Repository,
		SourceRevision: envelope.Payload.Source.Revision, Format: envelope.Payload.Model.Format,
		ComponentDigests: components, SignerKeyID: envelope.Signature.KeyID,
		ExpiresAt: envelope.Payload.ExpiresAt.UTC(),
	}
	signed, err := APISigningBytes(envelope.Payload.DestinationTenant, statement)
	if err != nil {
		return nil, err
	}
	statement.Signature = ed25519.Sign(privateKey, signed)
	return &APIRequest{
		Mutation: APIMutation{IdempotencyKey: envelope.ReceiptID}, Statement: statement,
	}, nil
}

// VerifyAPIRequest checks the detached strict receipt/API projection binding
// and the independent api#441 signature. It does not claim source resolution or
// any of the explicitly unknown model assurance dimensions.
func VerifyAPIRequest(envelope Envelope, request APIRequest, anchor TrustAnchor) error {
	if err := validateEnvelope(envelope); err != nil {
		return err
	}
	publicKey, err := decodeAnchor(anchor)
	if err != nil {
		return err
	}
	if anchor.OriginTenant != envelope.Payload.OriginTenant || anchor.DestinationTenant != envelope.Payload.DestinationTenant ||
		anchor.Publisher != envelope.Payload.Publisher || anchor.KeyID != envelope.Signature.KeyID {
		return errors.New("API trust anchor does not bind the signed origin, destination, publisher, and key")
	}
	// Compare the projection directly; no private key is needed.
	if request.Mutation.IdempotencyKey != envelope.ReceiptID {
		return errors.New("API idempotency key is not the acquisition receipt ID")
	}
	weights, ok := weightsArtifact(envelope.Payload)
	if !ok || envelope.Payload.Coverage.State != CoverageComplete {
		return errors.New("API statement requires complete declared acquisition")
	}
	statement := request.Statement
	if statement.OriginTenant != envelope.Payload.OriginTenant ||
		statement.Publisher != envelope.Payload.Publisher ||
		statement.ArtifactSHA256 != weights.SHA256 ||
		statement.SourceRepository != envelope.Payload.Source.Repository ||
		statement.SourceRevision != envelope.Payload.Source.Revision ||
		statement.Format != envelope.Payload.Model.Format ||
		statement.SignerKeyID != envelope.Signature.KeyID ||
		!statement.ExpiresAt.Equal(envelope.Payload.ExpiresAt) {
		return errors.New("API statement does not match the signed acquisition payload")
	}
	components := make([]string, 0, len(envelope.Payload.Artifacts))
	for _, artifact := range envelope.Payload.Artifacts {
		components = append(components, artifact.SHA256)
	}
	if !equalStrings(statement.ComponentDigests, components) {
		return errors.New("API component digests do not match exact acquisition coverage")
	}
	signed, err := APISigningBytes(envelope.Payload.DestinationTenant, statement)
	if err != nil {
		return err
	}
	if !ed25519.Verify(publicKey, signed, statement.Signature) {
		return errors.New("invalid api#441 model statement signature")
	}
	return nil
}

func equalStrings(left, right []string) bool {
	if len(left) != len(right) {
		return false
	}
	for i := range left {
		if left[i] != right[i] {
			return false
		}
	}
	return true
}

// BuildHandoff verifies receipt trust at an explicit time and adds a separately
// signed API request only when declared coverage is complete. at is not emitted,
// preserving byte-for-byte deterministic retries before expiry.
func BuildHandoff(envelope Envelope, anchor TrustAnchor, privateKey ed25519.PrivateKey, at time.Time) (*Handoff, error) {
	verification, err := VerifyEnvelope(envelope, []TrustAnchor{anchor}, at, Observation{})
	if err != nil {
		return nil, err
	}
	if verification.Signature != StateValid || verification.Key != StateValid || verification.Freshness != StateValid {
		return nil, errors.New("untrusted, revoked, or expired acquisition cannot be handed off")
	}
	// Caller hints are valid only in a standalone receipt. They are unsigned and
	// may contain caller-specific text, so never copy them into transport bytes.
	receipt := envelope
	receipt.Caller = nil
	handoff := &Handoff{
		Schema: HandoffSchema, SourceID: envelope.ReceiptID, ObservedAt: envelope.Payload.IssuedAt,
		Receipt: receipt, Signer: KeyMetadata{
			KeyID: anchor.KeyID, OriginTenant: anchor.OriginTenant, DestinationTenant: anchor.DestinationTenant,
			Publisher: anchor.Publisher, NotBefore: anchor.NotBefore.UTC(), ExpiresAt: anchor.ExpiresAt.UTC(),
			Revocation: anchor.Revocation,
		},
		APIState: "withheld_incomplete",
	}
	if envelope.Payload.Coverage.State == CoverageComplete {
		request, err := newAPIRequest(envelope, privateKey)
		if err != nil {
			return nil, err
		}
		if err := VerifyAPIRequest(envelope, *request, anchor); err != nil {
			return nil, err
		}
		handoff.APIState = "eligible"
		handoff.APIRequest = request
	}
	if err := cacheValidatedHandoff(handoff); err != nil {
		return nil, err
	}
	return handoff, nil
}

func cloneSlice[T any](values []T) []T {
	if values == nil {
		return nil
	}
	return append(make([]T, 0, len(values)), values...)
}

func cloneHandoffValue(handoff Handoff) Handoff {
	clone := handoff
	clone.cache = nil
	clone.Receipt.Payload.Artifacts = cloneSlice(handoff.Receipt.Payload.Artifacts)
	clone.Receipt.Payload.Coverage.Roles = cloneSlice(handoff.Receipt.Payload.Coverage.Roles)
	clone.Receipt.Payload.Coverage.Gaps = cloneSlice(handoff.Receipt.Payload.Coverage.Gaps)
	if handoff.Receipt.Caller != nil {
		caller := *handoff.Receipt.Caller
		clone.Receipt.Caller = &caller
	}
	if handoff.Signer.Revocation.RevokedAt != nil {
		revokedAt := *handoff.Signer.Revocation.RevokedAt
		clone.Signer.Revocation.RevokedAt = &revokedAt
	}
	if handoff.APIRequest != nil {
		request := *handoff.APIRequest
		request.Statement.ComponentDigests = cloneSlice(handoff.APIRequest.Statement.ComponentDigests)
		request.Statement.Signature = cloneSlice(handoff.APIRequest.Statement.Signature)
		clone.APIRequest = &request
	}
	return clone
}

func marshalHandoffJSON(handoff Handoff) ([]byte, error) {
	handoffJSONMarshalCalls.Add(1)
	return json.Marshal(handoff)
}

func cacheValidatedHandoff(handoff *Handoff) error {
	if err := validateHandoff(*handoff); err != nil {
		return err
	}
	data, err := marshalHandoffJSON(*handoff)
	if err != nil {
		return err
	}
	if len(data) > MaxHandoffBytes {
		return errors.New("model acquisition Hydraulics handoff exceeds its byte bound")
	}
	handoff.cache = &handoffCache{wire: data, snapshot: cloneHandoffValue(*handoff)}
	return nil
}

// MarshalHandoff enforces the profile's 128 KiB Hydraulics body ceiling.
// BuildHandoff and ParseHandoff cache one validated canonical encoding. Copies
// reuse those bytes across CLI output and transport retries, but any mutation
// falls back to full validation and re-encoding rather than emitting stale data.
func MarshalHandoff(handoff Handoff) ([]byte, error) {
	if handoff.cache != nil {
		current := handoff
		current.cache = nil
		if reflect.DeepEqual(current, handoff.cache.snapshot) {
			return bytes.Clone(handoff.cache.wire), nil
		}
	}
	if err := validateHandoff(handoff); err != nil {
		return nil, err
	}
	data, err := marshalHandoffJSON(handoff)
	if err != nil {
		return nil, err
	}
	if len(data) > MaxHandoffBytes {
		return nil, errors.New("model acquisition Hydraulics handoff exceeds its byte bound")
	}
	return data, nil
}

func validateHandoff(handoff Handoff) error {
	if handoff.Schema != HandoffSchema || handoff.SourceID != handoff.Receipt.ReceiptID ||
		!handoff.ObservedAt.Equal(handoff.Receipt.Payload.IssuedAt) {
		return errors.New("invalid versioned handoff identity")
	}
	if err := validateEnvelope(handoff.Receipt); err != nil {
		return err
	}
	if handoff.Receipt.Caller != nil {
		return errors.New("Hydraulics handoff must not contain unsigned caller hints")
	}
	if handoff.Signer.KeyID != handoff.Receipt.Signature.KeyID ||
		handoff.Signer.OriginTenant != handoff.Receipt.Payload.OriginTenant ||
		handoff.Signer.DestinationTenant != handoff.Receipt.Payload.DestinationTenant ||
		handoff.Signer.Publisher != handoff.Receipt.Payload.Publisher {
		return errors.New("handoff signer metadata does not match receipt")
	}
	if handoff.Signer.NotBefore.IsZero() || handoff.Signer.ExpiresAt.IsZero() {
		return errors.New("handoff signer validity is required")
	}
	switch handoff.APIState {
	case "eligible":
		if handoff.APIRequest == nil || handoff.Receipt.Payload.Coverage.State != CoverageComplete {
			return errors.New("eligible handoff lacks a complete API statement")
		}
	case "withheld_incomplete":
		if handoff.APIRequest != nil || handoff.Receipt.Payload.Coverage.State != CoverageIncomplete {
			return errors.New("incomplete handoff must withhold API registration")
		}
	default:
		return errors.New("invalid handoff API state")
	}
	return nil
}

// ParseHandoff performs strict structural validation. Consumers must still call
// VerifyEnvelope and VerifyAPIRequest before making a trust decision.
func ParseHandoff(data []byte) (*Handoff, error) {
	var handoff Handoff
	if err := strictDecode(data, MaxHandoffBytes, &handoff); err != nil {
		return nil, err
	}
	if err := cacheValidatedHandoff(&handoff); err != nil {
		return nil, err
	}
	return &handoff, nil
}

// MarshalAPIRequest returns only the bounded RegisterModelStatement request.
// No artifact name, local path, caller hint, or model byte is included.
func MarshalAPIRequest(request APIRequest) ([]byte, error) {
	data, err := json.Marshal(request)
	if err != nil {
		return nil, err
	}
	if len(data) > MaxAPIBytes {
		return nil, errors.New("model API request exceeds its byte bound")
	}
	return data, nil
}

// ParseAPIRequest strictly decodes the bounded API compatibility request.
func ParseAPIRequest(data []byte) (*APIRequest, error) {
	var request APIRequest
	if err := strictDecode(data, MaxAPIBytes, &request); err != nil {
		return nil, err
	}
	if len(request.Statement.Signature) != ed25519.SignatureSize {
		return nil, errors.New("API statement signature must be 64 bytes")
	}
	return &request, nil
}

// HandoffPublisher is implemented by a dedicated Hydraulics HTTP/NATS adapter.
// The interface accepts only the already bounded metadata envelope.
type HandoffPublisher interface {
	PublishHandoff(context.Context, []byte) error
}

// PublishHandoff performs one attempt. Callers retry with the same Handoff and
// therefore the same bytes/idempotency key after uncertain transport outcomes.
func PublishHandoff(ctx context.Context, publisher HandoffPublisher, handoff Handoff) error {
	if publisher == nil {
		return errors.New("Hydraulics publisher is required")
	}
	data, err := MarshalHandoff(handoff)
	if err != nil {
		return err
	}
	return publisher.PublishHandoff(ctx, data)
}

// EncodePublicKey is the canonical trust-fixture representation.
func EncodePublicKey(publicKey ed25519.PublicKey) string {
	return base64.StdEncoding.EncodeToString(publicKey)
}
