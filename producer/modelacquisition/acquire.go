// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
)

// ProduceOptions controls only local resource use. Timestamps and all semantic
// fields come from Spec, so retrying the same Spec is deterministic.
type ProduceOptions struct {
	BufferSize int
}

// Hash streams a reader into SHA-256 with a fixed reusable buffer. It never
// sizes an allocation from artifact length and never retains artifact bytes.
func Hash(ctx context.Context, reader io.Reader, bufferSize int) (string, int64, error) {
	if reader == nil {
		return "", 0, errors.New("artifact reader is required")
	}
	if bufferSize == 0 {
		bufferSize = DefaultBuffer
	}
	if bufferSize < MinBuffer || bufferSize > MaxBuffer {
		return "", 0, fmt.Errorf("hash buffer must be between %d and %d bytes", MinBuffer, MaxBuffer)
	}
	digest := sha256.New()
	buffer := make([]byte, bufferSize)
	var size int64
	emptyReads := 0
	for {
		if err := ctx.Err(); err != nil {
			return "", 0, err
		}
		n, readErr := reader.Read(buffer)
		if n < 0 || n > len(buffer) {
			return "", 0, errors.New("artifact reader returned an invalid byte count")
		}
		if n > 0 {
			if int64(n) > math.MaxInt64-size {
				return "", 0, errors.New("artifact size overflows int64")
			}
			if _, err := digest.Write(buffer[:n]); err != nil {
				return "", 0, err
			}
			size += int64(n)
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return "", 0, readErr
		}
		if n == 0 {
			// Readers may legally return (0, nil), but a broken reader must not
			// cause an unbounded spin.
			emptyReads++
			if emptyReads >= 100 {
				return "", 0, io.ErrNoProgress
			}
			continue
		}
		emptyReads = 0
	}
	return hex.EncodeToString(digest.Sum(nil)), size, nil
}

type fileOpenError struct{ err error }

func (e fileOpenError) Error() string { return e.err.Error() }
func (e fileOpenError) Unwrap() error { return e.err }

type fileObservation struct {
	digest string
	size   int64
	info   os.FileInfo
}

type observeFileFunc func(context.Context, string, int) (fileObservation, error)

type fileChangedError struct{ reason string }

func (e fileChangedError) Error() string { return "artifact changed during acquisition: " + e.reason }

func observeFile(ctx context.Context, path string, bufferSize int) (fileObservation, error) {
	file, err := os.Open(path)
	if err != nil {
		return fileObservation{}, fileOpenError{err: err}
	}
	before, beforeErr := file.Stat()
	digest, size, hashErr := Hash(ctx, file, bufferSize)
	after, afterErr := file.Stat()
	closeErr := file.Close()
	if beforeErr != nil {
		return fileObservation{}, beforeErr
	}
	if hashErr != nil {
		return fileObservation{}, hashErr
	}
	if afterErr != nil {
		return fileObservation{}, afterErr
	}
	if closeErr != nil {
		return fileObservation{}, closeErr
	}
	if !os.SameFile(before, after) || before.Size() != after.Size() || !before.ModTime().Equal(after.ModTime()) {
		return fileObservation{}, fileChangedError{reason: "file identity, size, or modification time changed while hashing"}
	}
	if size != after.Size() {
		return fileObservation{}, fileChangedError{reason: "bytes hashed do not match the stable file size"}
	}
	return fileObservation{digest: digest, size: size, info: after}, nil
}

func hashFile(ctx context.Context, path string, bufferSize int) (string, int64, error) {
	observation, err := observeFile(ctx, path, bufferSize)
	return observation.digest, observation.size, err
}

func canonicalArtifactPath(path string) (string, error) {
	absolute, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	absolute = filepath.Clean(absolute)
	resolved, err := filepath.EvalSymlinks(absolute)
	if err == nil {
		absolute = filepath.Clean(resolved)
	}
	return absolute, nil
}

func sameSizeExpectation(left, right *int64) bool {
	if left == nil || right == nil {
		return left == nil && right == nil
	}
	return *left == *right
}

type cachedFileObservation struct {
	observation  fileObservation
	expectedSHA  string
	expectedSize *int64
}

// Acquire observes the exact declared set. Open/read failures and expectation
// mismatches become signed gaps; the producer does not silently omit them.
// Successful files are hashed once per canonical path. Aliases must declare
// identical expectations and retain the same file identity, size, and mtime.
func Acquire(ctx context.Context, spec Spec, options ProduceOptions) (Payload, error) {
	return acquireWithHasher(ctx, spec, options, observeFile)
}

func acquireWithHasher(ctx context.Context, spec Spec, options ProduceOptions, hasher observeFileFunc) (Payload, error) {
	if err := validateSpec(spec); err != nil {
		return Payload{}, err
	}
	declared := append([]ArtifactSpec(nil), spec.Artifacts...)
	sort.Slice(declared, func(i, j int) bool { return declared[i].Name < declared[j].Name })
	artifacts := make([]Artifact, 0, len(declared))
	gaps := make([]Gap, 0)
	roles := make(map[string]*RoleCoverage)
	for _, item := range declared {
		roles[item.Role] = &RoleCoverage{Role: item.Role}
	}
	cache := make(map[string]cachedFileObservation, len(declared))
	for _, item := range declared {
		if err := ctx.Err(); err != nil {
			return Payload{}, err
		}
		role := roles[item.Role]
		role.Expected++
		canonicalPath, err := canonicalArtifactPath(item.Path)
		if err != nil {
			return Payload{}, err
		}
		var observation fileObservation
		cached, ok := cache[canonicalPath]
		if ok {
			if cached.expectedSHA != item.ExpectedSHA256 || !sameSizeExpectation(cached.expectedSize, item.ExpectedSize) {
				return Payload{}, fmt.Errorf("canonical file aliases for %q have conflicting digest/size expectations", item.Name)
			}
			current, err := os.Stat(canonicalPath)
			if err != nil {
				return Payload{}, fmt.Errorf("cached artifact could not be checked again: %w", err)
			}
			if !os.SameFile(cached.observation.info, current) || current.Size() != cached.observation.size ||
				!current.ModTime().Equal(cached.observation.info.ModTime()) {
				return Payload{}, fileChangedError{reason: "cached file identity, size, or modification time differs between aliases"}
			}
			observation = cached.observation
		} else {
			observation, err = hasher(ctx, canonicalPath, options.BufferSize)
			if err != nil {
				if ctx.Err() != nil {
					return Payload{}, ctx.Err()
				}
				var changed fileChangedError
				if errors.As(err, &changed) {
					return Payload{}, changed
				}
				reason := "read_failed"
				var openErr fileOpenError
				if errors.As(err, &openErr) {
					reason = "open_failed"
				}
				gaps = append(gaps, Gap{Name: item.Name, Role: item.Role, Reason: reason})
				continue
			}
			var expectedSize *int64
			if item.ExpectedSize != nil {
				value := *item.ExpectedSize
				expectedSize = &value
			}
			cache[canonicalPath] = cachedFileObservation{
				observation: observation, expectedSHA: item.ExpectedSHA256, expectedSize: expectedSize,
			}
		}
		digest, size := observation.digest, observation.size
		artifacts = append(artifacts, Artifact{
			Name: item.Name, Role: item.Role, Format: item.Format,
			SHA256: digest, Size: size, Acquired: "streamed",
		})
		role.Observed++
		digestMismatch := item.ExpectedSHA256 != "" && item.ExpectedSHA256 != digest
		sizeMismatch := item.ExpectedSize != nil && *item.ExpectedSize != size
		switch {
		case digestMismatch && sizeMismatch:
			gaps = append(gaps, Gap{Name: item.Name, Role: item.Role, Reason: "digest_and_size_mismatch"})
		case digestMismatch:
			gaps = append(gaps, Gap{Name: item.Name, Role: item.Role, Reason: "digest_mismatch"})
		case sizeMismatch:
			gaps = append(gaps, Gap{Name: item.Name, Role: item.Role, Reason: "size_mismatch"})
		default:
			role.Verified++
		}
	}
	coverage := Coverage{
		Scope: "declared_artifact_set", Expected: len(declared), Observed: len(artifacts),
		OutsideDeclaredSet: StateUnknown, State: CoverageComplete,
		Roles: make([]RoleCoverage, 0, len(roles)),
	}
	for _, roleName := range roleOrder {
		role := roles[roleName]
		if role == nil {
			continue
		}
		role.State = CoverageComplete
		if role.Verified != role.Expected {
			role.State = CoverageIncomplete
		}
		coverage.Roles = append(coverage.Roles, *role)
		coverage.Verified += role.Verified
	}
	if len(gaps) > 0 {
		coverage.State = CoverageIncomplete
		coverage.Gaps = gaps
	}
	return Payload{
		Profile: ReceiptSchema, OriginTenant: spec.OriginTenant,
		DestinationTenant: spec.DestinationTenant, Publisher: spec.Publisher,
		Model: spec.Model, Source: spec.Source, Artifacts: artifacts, Coverage: coverage,
		Limitations: Limitations{
			SourceRevision: "publisher_assertion_only", License: StateUnknown,
			TrainingProvenance: StateUnknown, SafetyOrQuality: StateUnknown,
			ProviderDataUse: StateUnknown, CurrentRevocation: "unknown_offline",
		},
		IssuedAt: spec.IssuedAt.UTC(), ExpiresAt: spec.ExpiresAt.UTC(),
	}, nil
}

type signedPayload struct {
	Domain            string          `json:"domain"`
	OriginTenant      string          `json:"origin_tenant"`
	DestinationTenant string          `json:"destination_tenant"`
	Payload           json.RawMessage `json:"payload"`
}

// AcquisitionSigningBytes returns domain/origin/destination-separated canonical
// JSON for the detached receipt signature.
func AcquisitionSigningBytes(payload Payload) ([]byte, error) {
	canonical, err := canonicalPayload(payload)
	if err != nil {
		return nil, err
	}
	return json.Marshal(signedPayload{
		Domain: SigningDomain, OriginTenant: payload.OriginTenant,
		DestinationTenant: payload.DestinationTenant, Payload: canonical,
	})
}

// Produce streams local artifacts and signs only their metadata and assertions.
func Produce(ctx context.Context, spec Spec, privateKey ed25519.PrivateKey, options ProduceOptions) (*Envelope, error) {
	if len(privateKey) != ed25519.PrivateKeySize {
		return nil, errors.New("an Ed25519 private key is required")
	}
	payload, err := Acquire(ctx, spec, options)
	if err != nil {
		return nil, err
	}
	signed, err := AcquisitionSigningBytes(payload)
	if err != nil {
		return nil, err
	}
	id, err := receiptID(payload)
	if err != nil {
		return nil, err
	}
	publicKey := privateKey.Public().(ed25519.PublicKey)
	envelope := &Envelope{
		Schema: ReceiptSchema, ReceiptID: id, Payload: payload,
		Signature: DetachedSignature{
			Algorithm: "ed25519", Domain: SigningDomain, KeyID: FederationKeyID(publicKey),
			Value: base64.StdEncoding.EncodeToString(ed25519.Sign(privateKey, signed)),
		},
		Caller: spec.Caller,
	}
	if err := validateEnvelope(*envelope); err != nil {
		return nil, err
	}
	return envelope, nil
}

// MarshalReceipt emits deterministic metadata-only JSON and enforces the
// producer's receipt size ceiling.
func MarshalReceipt(envelope Envelope) ([]byte, error) {
	if err := validateEnvelope(envelope); err != nil {
		return nil, err
	}
	data, err := json.Marshal(envelope)
	if err != nil {
		return nil, err
	}
	if len(data) > MaxReceiptBytes {
		return nil, errors.New("model acquisition receipt exceeds its byte bound")
	}
	return data, nil
}
