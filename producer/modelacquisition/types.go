// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

// Package modelacquisition produces and verifies metadata-only, signed model
// acquisition receipts. Model bytes are streamed locally and are never part of
// a receipt, Hydraulics handoff, or API registration request.
package modelacquisition

import "time"

const (
	// ReceiptSchema is the versioned, strict Chalk producer profile.
	ReceiptSchema = "crashoverride.chalk.model-acquisition-receipt.v1"
	// HandoffSchema is the versioned Hydraulics producer transport profile.
	HandoffSchema = "crashoverride.chalk.model-acquisition-handoff.v1"
	// SigningDomain separates Chalk acquisition signatures from every other use
	// of the same Ed25519 key.
	SigningDomain = "crashoverride.chalk.model-acquisition.v1"
	// APISigningDomain is pinned to crashappsec/api#441 Trust Exchange v1.
	APISigningDomain = "crashoverride.federation.model.v1"

	MaxArtifacts    = 64 // api#441 ModelStatement.component_digests bound
	MaxReceiptBytes = 96 * 1024
	MaxHandoffBytes = 128 * 1024
	MaxAPIBytes     = 64 * 1024
	DefaultBuffer   = 128 * 1024
	MinBuffer       = 4 * 1024
	MaxBuffer       = 1024 * 1024
	MaxValidity     = 24 * time.Hour

	RoleWeights        = "weights"
	RoleConfig         = "config"
	RoleTokenizer      = "tokenizer"
	RoleProcessor      = "processor"
	RoleComponent      = "component"
	CoverageComplete   = "complete"
	CoverageIncomplete = "incomplete"

	StateValid      = "valid"
	StateInvalid    = "invalid"
	StateMismatch   = "mismatch"
	StateStale      = "stale"
	StateUnknown    = "unknown"
	StateIncomplete = "incomplete"
	StateRevoked    = "revoked"
	StateUnanchored = "unanchored"
	StateNotChecked = "not_checked"
)

// Spec is local producer input. Path fields are used to open files and are
// deliberately absent from Payload and every downstream handoff.
type Spec struct {
	OriginTenant      string             `json:"origin_tenant"`
	DestinationTenant string             `json:"destination_tenant"`
	Publisher         string             `json:"publisher"`
	Model             ModelIdentity      `json:"model"`
	Source            SourceAssertion    `json:"source"`
	Artifacts         []ArtifactSpec     `json:"artifacts"`
	IssuedAt          time.Time          `json:"issued_at"`
	ExpiresAt         time.Time          `json:"expires_at"`
	Caller            *CallerInformation `json:"caller,omitempty"`
}

// ModelIdentity names the model release, not a mutable local path. URI must be
// absolute and cannot contain credentials, a query, or a fragment.
type ModelIdentity struct {
	Name    string `json:"name"`
	Version string `json:"version"`
	URI     string `json:"uri"`
	Format  string `json:"format"`
}

// SourceAssertion is signed by the producer/publisher key. It remains an
// assertion: neither Chalk nor api#441 independently resolves the revision.
type SourceAssertion struct {
	Repository string `json:"repository"`
	Revision   string `json:"revision"`
}

// ArtifactSpec describes one member of the exact declared acquisition set.
// ExpectedSHA256 and ExpectedSize are optional local acquisition checks.
type ArtifactSpec struct {
	Name           string `json:"name"`
	Role           string `json:"role"`
	Path           string `json:"path"`
	Format         string `json:"format"`
	ExpectedSHA256 string `json:"expected_sha256,omitempty"`
	ExpectedSize   *int64 `json:"expected_size,omitempty"`
}

// Artifact is an immutable local observation. Name is a normalized relative
// artifact name, never the producer's filesystem path.
type Artifact struct {
	Name     string `json:"name"`
	Role     string `json:"role"`
	Format   string `json:"format"`
	SHA256   string `json:"sha256"`
	Size     int64  `json:"size"`
	Acquired string `json:"acquired"`
}

// Gap records a failed or mismatched member without discarding the rest of the
// signed acquisition evidence. Reason is a closed, non-sensitive enum.
type Gap struct {
	Name   string `json:"name"`
	Role   string `json:"role"`
	Reason string `json:"reason"`
}

// RoleCoverage reports acquisition for every declared role.
type RoleCoverage struct {
	Role     string `json:"role"`
	Expected int    `json:"expected"`
	Observed int    `json:"observed"`
	Verified int    `json:"verified"`
	State    string `json:"state"`
}

// Coverage is exact only for the signed declared set. Files outside that set
// remain unknown even when State is complete.
type Coverage struct {
	Scope              string         `json:"scope"`
	State              string         `json:"state"`
	Expected           int            `json:"expected"`
	Observed           int            `json:"observed"`
	Verified           int            `json:"verified"`
	OutsideDeclaredSet string         `json:"outside_declared_set"`
	Roles              []RoleCoverage `json:"roles"`
	Gaps               []Gap          `json:"gaps,omitempty"`
}

// Limitations prevents a digest/signature match from being promoted into an
// unsupported provenance, legal, safety, or provider-behavior claim.
type Limitations struct {
	SourceRevision     string `json:"source_revision"`
	License            string `json:"license"`
	TrainingProvenance string `json:"training_provenance"`
	SafetyOrQuality    string `json:"safety_or_quality"`
	ProviderDataUse    string `json:"provider_data_use"`
	CurrentRevocation  string `json:"current_revocation"`
}

// Payload is the canonical signed portion of a receipt.
type Payload struct {
	Profile           string          `json:"profile"`
	OriginTenant      string          `json:"origin_tenant"`
	DestinationTenant string          `json:"destination_tenant"`
	Publisher         string          `json:"publisher"`
	Model             ModelIdentity   `json:"model"`
	Source            SourceAssertion `json:"source"`
	Artifacts         []Artifact      `json:"artifacts"`
	Coverage          Coverage        `json:"coverage"`
	Limitations       Limitations     `json:"limitations"`
	IssuedAt          time.Time       `json:"issued_at"`
	ExpiresAt         time.Time       `json:"expires_at"`
}

// DetachedSignature identifies the purpose-bound key. Public key material and
// revocation state come from a separately pinned TrustAnchor, not from the
// receipt's say-so.
type DetachedSignature struct {
	Algorithm string `json:"algorithm"`
	Domain    string `json:"domain"`
	KeyID     string `json:"key_id"`
	Value     string `json:"value"`
}

// CallerInformation is unsigned and informational. It is never consulted for
// verification and is omitted from both Hydraulics handoffs and API
// registration requests. Repository hints reject credentials, queries,
// fragments, and local filesystem paths.
type CallerInformation struct {
	Model            string `json:"model,omitempty"`
	SourceRepository string `json:"source_repository,omitempty"`
	SourceRevision   string `json:"source_revision,omitempty"`
}

// Envelope is a signed receipt plus explicitly unsigned caller hints.
type Envelope struct {
	Schema    string             `json:"schema"`
	ReceiptID string             `json:"receipt_id"`
	Payload   Payload            `json:"payload"`
	Signature DetachedSignature  `json:"signature"`
	Caller    *CallerInformation `json:"caller,omitempty"`
}

// RevocationMetadata is a point-in-time trust snapshot. Current external
// revocation/deletion remains unknown to offline verification.
type RevocationMetadata struct {
	State      string     `json:"state"` // not_revoked, revoked, or unknown
	ObservedAt time.Time  `json:"observed_at"`
	RevokedAt  *time.Time `json:"revoked_at,omitempty"`
	ReceiptRef string     `json:"receipt_ref"`
}

// TrustAnchor is provisioned out of band. Its key ID is api#441-compatible and
// binds the exact origin tenant, destination tenant, publisher subject, and
// MODEL purpose.
type TrustAnchor struct {
	KeyID             string             `json:"key_id"`
	PublicKey         string             `json:"public_key"`
	OriginTenant      string             `json:"origin_tenant"`
	DestinationTenant string             `json:"destination_tenant"`
	Publisher         string             `json:"publisher"`
	NotBefore         time.Time          `json:"not_before"`
	ExpiresAt         time.Time          `json:"expires_at"`
	Revocation        RevocationMetadata `json:"revocation"`
}

// TrustStore is a bounded collection of independently provisioned anchors.
type TrustStore struct {
	Schema string        `json:"schema"`
	Keys   []TrustAnchor `json:"keys"`
}

const TrustStoreSchema = "crashoverride.chalk.model-acquisition-trust.v1"

// Observation optionally compares independently supplied expectations with a
// valid signed assertion. Empty digest/source fields mean not checked.
type Observation struct {
	ArtifactSHA256   string `json:"artifact_sha256,omitempty"`
	SourceRepository string `json:"source_repository,omitempty"`
	SourceRevision   string `json:"source_revision,omitempty"`
}

// Verification keeps cryptographic trust, observation matching, freshness,
// coverage, and unsupported claims separate.
type Verification struct {
	Signature          string `json:"signature"`
	Key                string `json:"key"`
	Freshness          string `json:"freshness"`
	CurrentRevocation  string `json:"current_revocation"`
	ArtifactDigest     string `json:"artifact_digest"`
	SourceAssertion    string `json:"source_assertion"`
	SourceRevision     string `json:"source_revision"`
	ComponentCoverage  string `json:"component_coverage"`
	License            string `json:"license"`
	TrainingProvenance string `json:"training_provenance"`
	SafetyOrQuality    string `json:"safety_or_quality"`
	ProviderDataUse    string `json:"provider_data_use"`
	ReceiptTrusted     bool   `json:"receipt_trusted"`
	Accepted           bool   `json:"accepted"`
}
