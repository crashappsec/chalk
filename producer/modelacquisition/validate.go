// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

var roleOrder = []string{RoleWeights, RoleConfig, RoleTokenizer, RoleProcessor, RoleComponent}

func validateText(label, value string, max int) error {
	if value == "" {
		return fmt.Errorf("%s is required", label)
	}
	if len(value) > max {
		return fmt.Errorf("%s exceeds %d bytes", label, max)
	}
	if !utf8.ValidString(value) || strings.TrimSpace(value) != value {
		return fmt.Errorf("%s is not clean UTF-8", label)
	}
	for _, r := range value {
		if unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			return fmt.Errorf("%s contains a control or non-canonical separator character", label)
		}
	}
	return nil
}

func validateDigest(label, value string) error {
	if len(value) != sha256.Size*2 {
		return fmt.Errorf("%s must contain 64 lowercase hexadecimal characters", label)
	}
	for _, c := range value {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return fmt.Errorf("%s must contain 64 lowercase hexadecimal characters", label)
		}
	}
	return nil
}

func validateRevision(value string) error {
	if len(value) != 40 && len(value) != 64 {
		return errors.New("source revision must be an immutable 40- or 64-character commit ID")
	}
	return validateDigestLike("source revision", value)
}

func validateDigestLike(label, value string) error {
	for _, c := range value {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return fmt.Errorf("%s must be lowercase hexadecimal", label)
		}
	}
	return nil
}

func validateFormat(label, value string) error {
	if err := validateText(label, value, 128); err != nil {
		return err
	}
	for i, c := range value {
		valid := c >= 'a' && c <= 'z' || c >= '0' && c <= '9'
		if i > 0 && (c == '.' || c == '+' || c == '_' || c == '-') {
			valid = true
		}
		if !valid {
			return fmt.Errorf("%s must be a lowercase format token", label)
		}
	}
	return nil
}

func validateURI(label, value string, max int) error {
	if err := validateText(label, value, max); err != nil {
		return err
	}
	u, err := url.Parse(value)
	if err != nil || !u.IsAbs() || u.Scheme == "" {
		return fmt.Errorf("%s must be an absolute URI", label)
	}
	if strings.EqualFold(u.Scheme, "file") ||
		(len(value) >= 3 && value[1] == ':' && (value[2] == '/' || value[2] == '\\')) {
		return fmt.Errorf("%s cannot be a local filesystem path", label)
	}
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return fmt.Errorf("%s cannot contain credentials, a query, or a fragment", label)
	}
	return nil
}

func validateArtifactName(name string) error {
	if err := validateText("artifact name", name, 256); err != nil {
		return err
	}
	if strings.Contains(name, "\\") || strings.HasPrefix(name, "/") {
		return errors.New("artifact name must use relative slash-separated form")
	}
	parts := strings.Split(name, "/")
	for _, part := range parts {
		if part == "" || part == "." || part == ".." {
			return errors.New("artifact name contains a non-canonical path segment")
		}
	}
	return nil
}

func validRole(role string) bool {
	for _, candidate := range roleOrder {
		if role == candidate {
			return true
		}
	}
	return false
}

func validateTimes(issuedAt, expiresAt time.Time) error {
	if issuedAt.IsZero() || expiresAt.IsZero() {
		return errors.New("issued_at and expires_at are required")
	}
	if issuedAt.Format(time.RFC3339Nano) != issuedAt.UTC().Format(time.RFC3339Nano) ||
		expiresAt.Format(time.RFC3339Nano) != expiresAt.UTC().Format(time.RFC3339Nano) {
		return errors.New("receipt timestamps must use canonical UTC")
	}
	if !issuedAt.Before(expiresAt) {
		return errors.New("issued_at must precede expires_at")
	}
	if expiresAt.Sub(issuedAt) > MaxValidity {
		return fmt.Errorf("receipt validity cannot exceed %s", MaxValidity)
	}
	return nil
}

func validateCaller(caller *CallerInformation) error {
	if caller == nil {
		return nil
	}
	if caller.Model != "" {
		if err := validateText("caller model", caller.Model, 512); err != nil {
			return err
		}
	}
	if caller.SourceRepository != "" {
		if err := validateURI("caller source repository", caller.SourceRepository, 512); err != nil {
			return err
		}
	}
	if caller.SourceRevision != "" {
		if err := validateRevision(caller.SourceRevision); err != nil {
			return fmt.Errorf("caller source revision: %w", err)
		}
	}
	return nil
}

func validateModel(model ModelIdentity) error {
	if err := validateText("model name", model.Name, 512); err != nil {
		return err
	}
	if err := validateText("model version", model.Version, 256); err != nil {
		return err
	}
	if err := validateURI("model URI", model.URI, 2048); err != nil {
		return err
	}
	return validateFormat("model format", model.Format)
}

func validateSource(source SourceAssertion) error {
	if err := validateURI("source repository", source.Repository, 512); err != nil {
		return err
	}
	return validateRevision(source.Revision)
}

func validateSpec(spec Spec) error {
	if err := validateText("origin tenant", spec.OriginTenant, 256); err != nil {
		return err
	}
	if err := validateText("destination tenant", spec.DestinationTenant, 256); err != nil {
		return err
	}
	if err := validateText("publisher", spec.Publisher, 512); err != nil {
		return err
	}
	if err := validateModel(spec.Model); err != nil {
		return err
	}
	if err := validateSource(spec.Source); err != nil {
		return err
	}
	if err := validateTimes(spec.IssuedAt, spec.ExpiresAt); err != nil {
		return err
	}
	if err := validateCaller(spec.Caller); err != nil {
		return err
	}
	if len(spec.Artifacts) == 0 || len(spec.Artifacts) > MaxArtifacts {
		return fmt.Errorf("declared artifact count must be between 1 and %d", MaxArtifacts)
	}
	seen := make(map[string]struct{}, len(spec.Artifacts))
	weights := 0
	for i, artifact := range spec.Artifacts {
		if err := validateArtifactName(artifact.Name); err != nil {
			return fmt.Errorf("artifact %d: %w", i, err)
		}
		if _, ok := seen[artifact.Name]; ok {
			return fmt.Errorf("duplicate artifact name %q", artifact.Name)
		}
		seen[artifact.Name] = struct{}{}
		if !validRole(artifact.Role) {
			return fmt.Errorf("artifact %q has an invalid role", artifact.Name)
		}
		if artifact.Role == RoleWeights {
			weights++
		}
		if err := validateText("artifact local path", artifact.Path, 4096); err != nil {
			return err
		}
		if err := validateFormat("artifact format", artifact.Format); err != nil {
			return err
		}
		if artifact.ExpectedSHA256 != "" {
			if err := validateDigest("expected artifact digest", artifact.ExpectedSHA256); err != nil {
				return err
			}
		}
		if artifact.ExpectedSize != nil && *artifact.ExpectedSize < 0 {
			return errors.New("expected artifact size cannot be negative")
		}
	}
	if weights != 1 {
		return errors.New("exactly one weights artifact must be declared")
	}
	return nil
}

func canonicalPayload(payload Payload) ([]byte, error) {
	if err := validatePayload(payload); err != nil {
		return nil, err
	}
	return json.Marshal(payload)
}

func validatePayload(payload Payload) error {
	if payload.Profile != ReceiptSchema {
		return errors.New("unsupported acquisition payload profile")
	}
	spec := Spec{
		OriginTenant: payload.OriginTenant, DestinationTenant: payload.DestinationTenant,
		Publisher: payload.Publisher, Model: payload.Model, Source: payload.Source,
		IssuedAt: payload.IssuedAt, ExpiresAt: payload.ExpiresAt,
	}
	if err := validateText("origin tenant", spec.OriginTenant, 256); err != nil {
		return err
	}
	if err := validateText("destination tenant", spec.DestinationTenant, 256); err != nil {
		return err
	}
	if err := validateText("publisher", spec.Publisher, 512); err != nil {
		return err
	}
	if err := validateModel(spec.Model); err != nil {
		return err
	}
	if err := validateSource(spec.Source); err != nil {
		return err
	}
	if err := validateTimes(spec.IssuedAt, spec.ExpiresAt); err != nil {
		return err
	}
	if len(payload.Artifacts) > MaxArtifacts || len(payload.Coverage.Gaps) > MaxArtifacts {
		return errors.New("too many acquisition artifacts or gaps")
	}
	if payload.Artifacts == nil || payload.Coverage.Roles == nil {
		return errors.New("artifact and role coverage arrays must be present, including when empty")
	}
	if payload.Limitations != (Limitations{
		SourceRevision: "publisher_assertion_only", License: StateUnknown,
		TrainingProvenance: StateUnknown, SafetyOrQuality: StateUnknown,
		ProviderDataUse: StateUnknown, CurrentRevocation: "unknown_offline",
	}) {
		return errors.New("invalid acquisition limitations")
	}
	if payload.Coverage.Scope != "declared_artifact_set" || payload.Coverage.OutsideDeclaredSet != StateUnknown {
		return errors.New("invalid acquisition coverage scope")
	}

	type identity struct{ role string }
	declared := make(map[string]identity, len(payload.Artifacts)+len(payload.Coverage.Gaps))
	observed := make(map[string]Artifact, len(payload.Artifacts))
	mismatch := make(map[string]struct{})
	weights := 0
	previousName := ""
	for i, artifact := range payload.Artifacts {
		if err := validateArtifactName(artifact.Name); err != nil {
			return err
		}
		if i > 0 && previousName >= artifact.Name {
			return errors.New("artifacts must have unique names in lexicographic order")
		}
		previousName = artifact.Name
		if !validRole(artifact.Role) {
			return errors.New("artifact has an invalid role")
		}
		if artifact.Role == RoleWeights {
			weights++
		}
		if err := validateFormat("artifact format", artifact.Format); err != nil {
			return err
		}
		if err := validateDigest("artifact digest", artifact.SHA256); err != nil {
			return err
		}
		if artifact.Size < 0 || artifact.Acquired != "streamed" {
			return errors.New("invalid streamed artifact observation")
		}
		declared[artifact.Name] = identity{role: artifact.Role}
		observed[artifact.Name] = artifact
	}
	gapNames := make(map[string]struct{}, len(payload.Coverage.Gaps))
	previousGapName := ""
	for i, gap := range payload.Coverage.Gaps {
		if err := validateArtifactName(gap.Name); err != nil {
			return err
		}
		if i > 0 && previousGapName >= gap.Name {
			return errors.New("acquisition gaps must have unique names in lexicographic order")
		}
		previousGapName = gap.Name
		if !validRole(gap.Role) {
			return errors.New("gap has an invalid role")
		}
		if _, ok := gapNames[gap.Name]; ok {
			return errors.New("duplicate acquisition gap")
		}
		gapNames[gap.Name] = struct{}{}
		switch gap.Reason {
		case "open_failed", "read_failed":
			if _, ok := observed[gap.Name]; ok {
				return errors.New("unread acquisition gap also has an observed artifact")
			}
			declared[gap.Name] = identity{role: gap.Role}
		case "digest_mismatch", "size_mismatch", "digest_and_size_mismatch":
			artifact, ok := observed[gap.Name]
			if !ok || artifact.Role != gap.Role {
				return errors.New("mismatch gap does not match an observed artifact")
			}
			mismatch[gap.Name] = struct{}{}
		default:
			return errors.New("invalid acquisition gap reason")
		}
	}
	if len(declared) == 0 || len(declared) > MaxArtifacts {
		return errors.New("invalid declared acquisition set size")
	}
	declaredWeights := 0
	for _, item := range declared {
		if item.role == RoleWeights {
			declaredWeights++
		}
	}
	if declaredWeights != 1 {
		return errors.New("exactly one weights artifact must be declared")
	}
	if weights != 1 && payload.Coverage.State == CoverageComplete {
		return errors.New("complete coverage requires exactly one observed weights artifact")
	}

	expectedRoles := make(map[string]*RoleCoverage)
	for name, item := range declared {
		if item.role == "" {
			return errors.New("acquisition identity has no role")
		}
		if _, ok := observed[name]; !ok && len(gapNames) == 0 {
			return errors.New("invalid acquisition identity")
		}
		rc := expectedRoles[item.role]
		if rc == nil {
			rc = &RoleCoverage{Role: item.role}
			expectedRoles[item.role] = rc
		}
		rc.Expected++
		if _, ok := observed[name]; ok {
			rc.Observed++
			if _, bad := mismatch[name]; !bad {
				rc.Verified++
			}
		}
	}
	expectedCoverage := Coverage{
		Scope: "declared_artifact_set", Expected: len(declared),
		Observed: len(payload.Artifacts), Verified: len(payload.Artifacts) - len(mismatch),
		OutsideDeclaredSet: StateUnknown, State: CoverageComplete,
		Roles: make([]RoleCoverage, 0, len(expectedRoles)), Gaps: payload.Coverage.Gaps,
	}
	if len(payload.Coverage.Gaps) > 0 || expectedCoverage.Verified != expectedCoverage.Expected {
		expectedCoverage.State = CoverageIncomplete
	}
	for _, role := range roleOrder {
		rc := expectedRoles[role]
		if rc == nil {
			continue
		}
		rc.State = CoverageComplete
		if rc.Verified != rc.Expected {
			rc.State = CoverageIncomplete
		}
		expectedCoverage.Roles = append(expectedCoverage.Roles, *rc)
	}
	if coverageIdentity(payload.Coverage) != coverageIdentity(expectedCoverage) {
		return errors.New("coverage counts, roles, or state do not match the declared acquisition set")
	}
	return nil
}

func coverageIdentity(c Coverage) string {
	// Gaps are checked independently; this comparison covers all aggregate and
	// per-role claims without depending on nil versus empty gap slices.
	copy := c
	copy.Gaps = nil
	data, _ := json.Marshal(copy)
	return string(data)
}

func receiptID(payload Payload) (string, error) {
	canonical, err := canonicalPayload(payload)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(canonical)
	return "mar_" + hex.EncodeToString(sum[:]), nil
}

// FederationKeyID mirrors api#441 exactly: utils.HashID joins the lowercase
// hex public key and fmt.Sprint(MODEL enum), whose value is
// FEDERATION_KEY_PURPOSE_MODEL, with a pipe before SHA-256 truncation.
func FederationKeyID(publicKey ed25519.PublicKey) string {
	sum := sha256.Sum256([]byte(hex.EncodeToString(publicKey) + "|FEDERATION_KEY_PURPOSE_MODEL"))
	return "fek_" + hex.EncodeToString(sum[:])[:28]
}

func decodeAnchor(anchor TrustAnchor) (ed25519.PublicKey, error) {
	if err := validateText("key ID", anchor.KeyID, 64); err != nil {
		return nil, err
	}
	if err := validateText("origin tenant", anchor.OriginTenant, 256); err != nil {
		return nil, err
	}
	if err := validateText("destination tenant", anchor.DestinationTenant, 256); err != nil {
		return nil, err
	}
	if err := validateText("publisher", anchor.Publisher, 512); err != nil {
		return nil, err
	}
	publicKey, err := base64.StdEncoding.Strict().DecodeString(anchor.PublicKey)
	if err != nil || len(publicKey) != ed25519.PublicKeySize || base64.StdEncoding.EncodeToString(publicKey) != anchor.PublicKey {
		return nil, errors.New("trust anchor public_key must be canonical base64 Ed25519 material")
	}
	if FederationKeyID(publicKey) != anchor.KeyID {
		return nil, errors.New("trust anchor key ID does not match MODEL-purpose public key")
	}
	if anchor.NotBefore.IsZero() || anchor.ExpiresAt.IsZero() || !anchor.NotBefore.Before(anchor.ExpiresAt) {
		return nil, errors.New("trust anchor validity interval is invalid")
	}
	if anchor.NotBefore.Format(time.RFC3339Nano) != anchor.NotBefore.UTC().Format(time.RFC3339Nano) ||
		anchor.ExpiresAt.Format(time.RFC3339Nano) != anchor.ExpiresAt.UTC().Format(time.RFC3339Nano) ||
		anchor.Revocation.ObservedAt.Format(time.RFC3339Nano) != anchor.Revocation.ObservedAt.UTC().Format(time.RFC3339Nano) {
		return nil, errors.New("trust anchor timestamps must use canonical UTC")
	}
	if anchor.Revocation.ObservedAt.IsZero() {
		return nil, errors.New("revocation observation time is required")
	}
	if err := validateText("revocation receipt reference", anchor.Revocation.ReceiptRef, 512); err != nil {
		return nil, err
	}
	switch anchor.Revocation.State {
	case "not_revoked":
		if anchor.Revocation.RevokedAt != nil {
			return nil, errors.New("not_revoked anchor cannot carry revoked_at")
		}
	case "revoked":
		if anchor.Revocation.RevokedAt == nil || anchor.Revocation.RevokedAt.IsZero() {
			return nil, errors.New("revoked anchor requires revoked_at")
		}
		if anchor.Revocation.RevokedAt.Format(time.RFC3339Nano) != anchor.Revocation.RevokedAt.UTC().Format(time.RFC3339Nano) {
			return nil, errors.New("revoked_at must use canonical UTC")
		}
	case StateUnknown:
	default:
		return nil, errors.New("invalid revocation snapshot state")
	}
	return publicKey, nil
}

func rejectDuplicateJSONKeys(data []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	var walkValue func() error
	walkValue = func() error {
		token, err := decoder.Token()
		if err != nil {
			return err
		}
		delimiter, ok := token.(json.Delim)
		if !ok {
			return nil
		}
		switch delimiter {
		case '{':
			seen := make(map[string]struct{})
			for decoder.More() {
				keyToken, err := decoder.Token()
				if err != nil {
					return err
				}
				key, ok := keyToken.(string)
				if !ok {
					return errors.New("JSON object key is not a string")
				}
				if _, exists := seen[key]; exists {
					return fmt.Errorf("duplicate JSON object key %q", key)
				}
				seen[key] = struct{}{}
				if err := walkValue(); err != nil {
					return err
				}
			}
			_, err = decoder.Token()
			return err
		case '[':
			for decoder.More() {
				if err := walkValue(); err != nil {
					return err
				}
			}
			_, err = decoder.Token()
			return err
		default:
			return errors.New("unexpected JSON delimiter")
		}
	}
	if err := walkValue(); err != nil {
		return err
	}
	if _, err := decoder.Token(); err != io.EOF {
		return errors.New("JSON input contains trailing values")
	}
	return nil
}

func strictDecode(data []byte, maximum int, target any) error {
	if len(data) == 0 || len(data) > maximum {
		return fmt.Errorf("JSON input size must be between 1 and %d bytes", maximum)
	}
	if !utf8.Valid(data) {
		return errors.New("JSON input must be valid UTF-8")
	}
	if err := rejectDuplicateJSONKeys(data); err != nil {
		return err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(target); err != nil {
		return err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return errors.New("JSON input contains trailing values")
	}
	return nil
}

// ParseEnvelope applies the strict wire schema and all internal coverage
// invariants. It does not verify the detached signature.
func ParseEnvelope(data []byte) (*Envelope, error) {
	var envelope Envelope
	if err := strictDecode(data, MaxReceiptBytes, &envelope); err != nil {
		return nil, err
	}
	if err := validateEnvelope(envelope); err != nil {
		return nil, err
	}
	return &envelope, nil
}

func validateEnvelope(envelope Envelope) error {
	if envelope.Schema != ReceiptSchema {
		return errors.New("unsupported acquisition receipt schema")
	}
	if err := validatePayload(envelope.Payload); err != nil {
		return err
	}
	id, err := receiptID(envelope.Payload)
	if err != nil || envelope.ReceiptID != id {
		return errors.New("receipt ID does not match canonical payload")
	}
	if envelope.Signature.Algorithm != "ed25519" || envelope.Signature.Domain != SigningDomain {
		return errors.New("unsupported acquisition signature profile")
	}
	if !strings.HasPrefix(envelope.Signature.KeyID, "fek_") || len(envelope.Signature.KeyID) != 32 {
		return errors.New("invalid signer key identity")
	}
	if err := validateDigestLike("signer key identity", strings.TrimPrefix(envelope.Signature.KeyID, "fek_")); err != nil {
		return err
	}
	signature, err := base64.StdEncoding.Strict().DecodeString(envelope.Signature.Value)
	if err != nil || len(signature) != ed25519.SignatureSize || base64.StdEncoding.EncodeToString(signature) != envelope.Signature.Value {
		return errors.New("detached signature must be canonical base64 Ed25519 material")
	}
	return validateCaller(envelope.Caller)
}

// ParseTrustStore validates a bounded trust snapshot and rejects duplicate or
// self-inconsistent key identities.
func ParseTrustStore(data []byte) (*TrustStore, error) {
	var store TrustStore
	if err := strictDecode(data, MaxReceiptBytes, &store); err != nil {
		return nil, err
	}
	if store.Schema != TrustStoreSchema || len(store.Keys) == 0 || len(store.Keys) > MaxArtifacts {
		return nil, errors.New("invalid model acquisition trust store")
	}
	seen := make(map[string]struct{}, len(store.Keys))
	for _, anchor := range store.Keys {
		if _, err := decodeAnchor(anchor); err != nil {
			return nil, err
		}
		if _, ok := seen[anchor.KeyID]; ok {
			return nil, errors.New("duplicate trust anchor")
		}
		seen[anchor.KeyID] = struct{}{}
	}
	sort.Slice(store.Keys, func(i, j int) bool { return store.Keys[i].KeyID < store.Keys[j].KeyID })
	return &store, nil
}
