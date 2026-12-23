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
	"io"
	"os"
	"path/filepath"
	"testing"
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
