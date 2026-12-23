// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"time"
)

func unknownVerification(payload Payload) Verification {
	return Verification{
		Signature: StateUnknown, Key: StateUnanchored, Freshness: StateUnknown,
		CurrentRevocation: StateUnknown, ArtifactDigest: StateNotChecked,
		SourceAssertion: StateNotChecked, SourceRevision: StateUnknown,
		ComponentCoverage: payload.Coverage.State, License: StateUnknown,
		TrainingProvenance: StateUnknown, SafetyOrQuality: StateUnknown,
		ProviderDataUse: StateUnknown,
	}
}

func weightsArtifact(payload Payload) (Artifact, bool) {
	var result Artifact
	found := false
	for _, artifact := range payload.Artifacts {
		if artifact.Role != RoleWeights {
			continue
		}
		if found {
			return Artifact{}, false
		}
		result, found = artifact, true
	}
	return result, found
}

func validateObservation(observation Observation) error {
	if observation.ArtifactSHA256 != "" {
		if err := validateDigest("observed artifact digest", observation.ArtifactSHA256); err != nil {
			return err
		}
	}
	if (observation.SourceRepository == "") != (observation.SourceRevision == "") {
		return errors.New("expected source repository and revision must be supplied together")
	}
	if observation.SourceRepository != "" {
		if err := validateURI("expected source repository", observation.SourceRepository, 512); err != nil {
			return err
		}
		if err := validateRevision(observation.SourceRevision); err != nil {
			return fmt.Errorf("expected source revision: %w", err)
		}
	}
	return nil
}

// VerifyEnvelope verifies a receipt against independently pinned trust at an
// explicit time. It performs no network access. CurrentRevocation therefore
// remains unknown even when the provisioned snapshot says not_revoked.
func VerifyEnvelope(envelope Envelope, anchors []TrustAnchor, at time.Time, observation Observation) (Verification, error) {
	if err := validateEnvelope(envelope); err != nil {
		return Verification{}, err
	}
	if at.IsZero() {
		return Verification{}, errors.New("explicit verification time is required")
	}
	if err := validateObservation(observation); err != nil {
		return Verification{}, err
	}
	at = at.UTC()
	payload := envelope.Payload
	result := unknownVerification(payload)
	switch {
	case at.Before(payload.IssuedAt):
		result.Freshness = StateInvalid
	case !at.Before(payload.ExpiresAt):
		result.Freshness = StateStale
	default:
		result.Freshness = StateValid
	}

	var selected *TrustAnchor
	for i := range anchors {
		if anchors[i].KeyID == envelope.Signature.KeyID {
			if selected != nil {
				return Verification{}, errors.New("duplicate signer trust anchor")
			}
			selected = &anchors[i]
		}
	}
	if selected != nil {
		publicKey, err := decodeAnchor(*selected)
		if err != nil {
			return Verification{}, err
		}
		signed, err := AcquisitionSigningBytes(payload)
		if err != nil {
			return Verification{}, err
		}
		signature, _ := base64.StdEncoding.Strict().DecodeString(envelope.Signature.Value)
		if ed25519.Verify(publicKey, signed, signature) {
			result.Signature = StateValid
		} else {
			result.Signature = StateInvalid
		}
		result.Key = StateValid
		switch {
		case selected.OriginTenant != payload.OriginTenant || selected.DestinationTenant != payload.DestinationTenant ||
			selected.Publisher != payload.Publisher:
			result.Key = StateUnanchored
		case at.Before(selected.NotBefore):
			result.Key = StateInvalid
		case !at.Before(selected.ExpiresAt):
			result.Key = StateStale
		case selected.Revocation.State == "revoked":
			result.Key = StateRevoked
		case selected.Revocation.State == StateUnknown:
			result.Key = StateUnknown
		}
	}

	if observation.ArtifactSHA256 != "" {
		weights, ok := weightsArtifact(payload)
		result.ArtifactDigest = StateMismatch
		if ok && weights.SHA256 == observation.ArtifactSHA256 {
			result.ArtifactDigest = StateValid
		}
	}
	if observation.SourceRepository != "" {
		result.SourceAssertion = StateMismatch
		if payload.Source.Repository == observation.SourceRepository && payload.Source.Revision == observation.SourceRevision {
			result.SourceAssertion = StateValid
		}
	}
	result.ReceiptTrusted = result.Signature == StateValid && result.Key == StateValid &&
		result.Freshness == StateValid && result.ComponentCoverage == CoverageComplete
	result.Accepted = result.ReceiptTrusted && result.ArtifactDigest != StateMismatch && result.SourceAssertion != StateMismatch
	return result, nil
}

// Verify parses and verifies a wire receipt in one operation.
func Verify(data []byte, store TrustStore, at time.Time, observation Observation) (Verification, error) {
	envelope, err := ParseEnvelope(data)
	if err != nil {
		return Verification{}, err
	}
	if store.Schema != TrustStoreSchema || len(store.Keys) > MaxArtifacts {
		return Verification{}, errors.New("invalid model acquisition trust store")
	}
	return VerifyEnvelope(*envelope, store.Keys, at, observation)
}
