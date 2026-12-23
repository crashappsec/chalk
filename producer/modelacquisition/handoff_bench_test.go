// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"os"
	"testing"
)

func benchmarkHandoff(b *testing.B) Handoff {
	b.Helper()
	data, err := os.ReadFile("testdata/handoff.json")
	if err != nil {
		b.Fatal(err)
	}
	handoff, err := ParseHandoff(data)
	if err != nil {
		b.Fatal(err)
	}
	b.SetBytes(int64(len(data)))
	return *handoff
}

func BenchmarkHandoffMarshalCached(b *testing.B) {
	handoff := benchmarkHandoff(b)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := MarshalHandoff(handoff); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkHandoffMarshalUncached(b *testing.B) {
	handoff := benchmarkHandoff(b)
	handoff.cache = nil
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := MarshalHandoff(handoff); err != nil {
			b.Fatal(err)
		}
	}
}
