// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type boundedPatternReader struct {
	remaining int
	offset    int
	maxAsked  int
}

func (r *boundedPatternReader) Read(buffer []byte) (int, error) {
	if len(buffer) > r.maxAsked {
		r.maxAsked = len(buffer)
	}
	if r.remaining == 0 {
		return 0, io.EOF
	}
	n := min(len(buffer), r.remaining)
	for i := 0; i < n; i++ {
		buffer[i] = byte((r.offset + i) % 251)
	}
	r.offset += n
	r.remaining -= n
	return n, nil
}

func TestHashLargeStreamUsesFixedBuffer(t *testing.T) {
	const size = 16 * 1024 * 1024
	reader := &boundedPatternReader{remaining: size}
	digest, observed, err := Hash(context.Background(), reader, MinBuffer)
	if err != nil {
		t.Fatal(err)
	}
	if observed != size || reader.maxAsked != MinBuffer {
		t.Fatalf("streaming bound failed: size=%d max read buffer=%d", observed, reader.maxAsked)
	}
	independent := sha256.New()
	independentReader := &boundedPatternReader{remaining: size}
	if _, err := io.CopyBuffer(independent, independentReader, make([]byte, 8192)); err != nil {
		t.Fatal(err)
	}
	if digest != hex.EncodeToString(independent.Sum(nil)) {
		t.Fatal("streamed digest disagrees with independent SHA-256")
	}
}

func writeLargeSafeTensors(t *testing.T, path string, tensorBytes int) int64 {
	t.Helper()
	header := map[string]any{
		"weight":       map[string]any{"dtype": "F32", "shape": []int{tensorBytes / 4}, "data_offsets": []int{0, tensorBytes}},
		"__metadata__": map[string]string{"format": "pt", "fixture": "large-streamed"},
	}
	headerJSON, err := json.Marshal(header)
	if err != nil {
		t.Fatal(err)
	}
	padding := (8 - len(headerJSON)%8) % 8
	headerJSON = append(headerJSON, bytes.Repeat([]byte{' '}, padding)...)
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := binary.Write(file, binary.LittleEndian, uint64(len(headerJSON))); err != nil {
		t.Fatal(err)
	}
	if _, err := file.Write(headerJSON); err != nil {
		t.Fatal(err)
	}
	buffer := make([]byte, 32*1024)
	for i := range buffer {
		buffer[i] = byte(i % 251)
	}
	remaining := tensorBytes
	for remaining > 0 {
		n := min(len(buffer), remaining)
		if _, err := file.Write(buffer[:n]); err != nil {
			t.Fatal(err)
		}
		remaining -= n
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	return int64(8 + len(headerJSON) + tensorBytes)
}

func TestLargeSafeTensorsAcquisitionAndHandoff(t *testing.T) {
	const tensorBytes = 8 * 1024 * 1024
	path := filepath.Join(t.TempDir(), "large.safetensors")
	expectedSize := writeLargeSafeTensors(t, path, tensorBytes)
	expectedDigest, size, err := hashFile(context.Background(), path, MinBuffer)
	if err != nil {
		t.Fatal(err)
	}
	if size != expectedSize {
		t.Fatalf("size mismatch: got %d want %d", size, expectedSize)
	}
	spec := fixtureSpec(t)
	spec.Artifacts = []ArtifactSpec{{
		Name: "large.safetensors", Role: RoleWeights, Path: path, Format: "safetensors",
		ExpectedSHA256: expectedDigest, ExpectedSize: &expectedSize,
	}}
	envelope, err := Produce(context.Background(), spec, fixtureKey, ProduceOptions{BufferSize: MinBuffer})
	if err != nil {
		t.Fatal(err)
	}
	if envelope.Payload.Coverage.State != CoverageComplete || envelope.Payload.Artifacts[0].Size != expectedSize {
		t.Fatalf("large streamed acquisition failed: %+v", envelope.Payload)
	}
	handoff, err := BuildHandoff(*envelope, fixtureAnchor(), fixtureKey, fixtureIssued.Add(1))
	if err != nil {
		t.Fatal(err)
	}
	wire, err := MarshalHandoff(*handoff)
	if err != nil {
		t.Fatal(err)
	}
	if len(wire) > MaxHandoffBytes || bytes.Contains(wire, []byte("large-streamed")) {
		t.Fatal("large model contents or an oversized body reached handoff")
	}
}

func canonicalAliasSpec(t *testing.T, path string, count int) Spec {
	t.Helper()
	spec := fixtureSpec(t)
	spec.Artifacts = make([]ArtifactSpec, 0, count)
	directory := filepath.Dir(path)
	for i := 0; i < count; i++ {
		role := RoleComponent
		if i == 0 {
			role = RoleWeights
		}
		artifactPath := path
		if i%2 == 1 {
			artifactPath = filepath.Join(directory, "aliases", "..", filepath.Base(path))
		}
		spec.Artifacts = append(spec.Artifacts, ArtifactSpec{
			Name: fmt.Sprintf("%02d-%s.bin", i, role), Role: role, Path: artifactPath, Format: "bin",
		})
	}
	return spec
}

func TestCanonicalFileAliasesHashOnlyOnce(t *testing.T) {
	path := filepath.Join(t.TempDir(), "model.bin")
	data := bytes.Repeat([]byte{0x5a}, 2*1024*1024)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	spec := canonicalAliasSpec(t, path, MaxArtifacts)
	digest := sha256.Sum256(data)
	size := int64(len(data))
	for i := range spec.Artifacts {
		spec.Artifacts[i].ExpectedSHA256 = hex.EncodeToString(digest[:])
		spec.Artifacts[i].ExpectedSize = &size
	}
	calls := 0
	payload, err := acquireWithHasher(context.Background(), spec, ProduceOptions{BufferSize: MinBuffer},
		func(ctx context.Context, path string, bufferSize int) (fileObservation, error) {
			calls++
			return observeFile(ctx, path, bufferSize)
		})
	if err != nil {
		t.Fatal(err)
	}
	if calls != 1 {
		t.Fatalf("64 canonical aliases caused %d file reads/hashes, want one", calls)
	}
	if payload.Coverage.State != CoverageComplete || payload.Coverage.Expected != MaxArtifacts ||
		payload.Coverage.Observed != MaxArtifacts || payload.Coverage.Verified != MaxArtifacts ||
		len(payload.Artifacts) != MaxArtifacts {
		t.Fatalf("cached aliases changed exact coverage: %+v", payload.Coverage)
	}

	conflicting := canonicalAliasSpec(t, path, 2)
	wrongSize := size + 1
	conflicting.Artifacts[0].ExpectedSize = &size
	conflicting.Artifacts[1].ExpectedSize = &wrongSize
	calls = 0
	_, err = acquireWithHasher(context.Background(), conflicting, ProduceOptions{},
		func(ctx context.Context, path string, bufferSize int) (fileObservation, error) {
			calls++
			return observeFile(ctx, path, bufferSize)
		})
	if err == nil || !strings.Contains(err.Error(), "conflicting digest/size expectations") {
		t.Fatalf("conflicting cached expectations were accepted: %v", err)
	}
	if calls != 1 {
		t.Fatalf("conflicting alias test hashed %d times, want one", calls)
	}
}

func TestCachedFileSizeAndMtimeChangesFail(t *testing.T) {
	for _, test := range []struct {
		name   string
		mutate func(*testing.T, string, []byte)
	}{
		{name: "size", mutate: func(t *testing.T, path string, data []byte) {
			if err := os.WriteFile(path, append(data, 0x01), 0o600); err != nil {
				t.Fatal(err)
			}
		}},
		{name: "mtime", mutate: func(t *testing.T, path string, _ []byte) {
			changed := time.Date(2031, 1, 2, 3, 4, 5, 0, time.UTC)
			if err := os.Chtimes(path, changed, changed); err != nil {
				t.Fatal(err)
			}
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "model.bin")
			data := bytes.Repeat([]byte{0x33}, 128*1024)
			if err := os.WriteFile(path, data, 0o600); err != nil {
				t.Fatal(err)
			}
			spec := canonicalAliasSpec(t, path, 2)
			calls := 0
			_, err := acquireWithHasher(context.Background(), spec, ProduceOptions{},
				func(ctx context.Context, canonicalPath string, bufferSize int) (fileObservation, error) {
					calls++
					observation, err := observeFile(ctx, canonicalPath, bufferSize)
					if err == nil && calls == 1 {
						test.mutate(t, canonicalPath, data)
					}
					return observation, err
				})
			var changed fileChangedError
			if !errors.As(err, &changed) {
				t.Fatalf("cached %s change did not abort acquisition: %v", test.name, err)
			}
			if calls != 1 {
				t.Fatalf("mutation test performed %d hashes, want one", calls)
			}
		})
	}
}

type failingReader struct{ err error }

func (r failingReader) Read([]byte) (int, error) { return 0, r.err }

type stalledReader struct{}

func (stalledReader) Read([]byte) (int, error) { return 0, nil }

func TestHashCancellationErrorsAndBounds(t *testing.T) {
	if _, _, err := Hash(context.Background(), failingReader{err: io.ErrUnexpectedEOF}, MinBuffer); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("reader error was hidden: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, _, err := Hash(ctx, &boundedPatternReader{remaining: 1}, MinBuffer); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancellation was ignored: %v", err)
	}
	if _, _, err := Hash(context.Background(), stalledReader{}, MinBuffer); !errors.Is(err, io.ErrNoProgress) {
		t.Fatalf("stalled reader caused an unbounded spin or wrong error: %v", err)
	}
	for _, size := range []int{MinBuffer - 1, MaxBuffer + 1} {
		if _, _, err := Hash(context.Background(), bytes.NewReader(nil), size); err == nil {
			t.Fatalf("invalid buffer size %d accepted", size)
		}
	}
}
