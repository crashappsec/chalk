// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestHydraulicsSchemaIsClosedAndMetadataOnly(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("schemas", "crashoverride.chalk.model-acquisition-handoff.v1.schema.json"))
	if err != nil {
		t.Fatal(err)
	}
	var schema any
	if err := json.Unmarshal(data, &schema); err != nil {
		t.Fatal(err)
	}
	forbiddenProperties := map[string]bool{
		"path": true, "local_path": true, "content": true, "contents": true,
		"raw": true, "raw_content": true, "model_bytes": true, "weights": true,
		"caller": true,
	}
	var walk func(any) error
	walk = func(node any) error {
		switch value := node.(type) {
		case map[string]any:
			if value["type"] == "object" && value["additionalProperties"] != false {
				t.Fatalf("open object schema at %+v", value)
			}
			if properties, ok := value["properties"].(map[string]any); ok {
				for name := range properties {
					if forbiddenProperties[name] {
						t.Fatalf("forbidden raw-content/producer-path property %q", name)
					}
				}
			}
			for _, child := range value {
				if err := walk(child); err != nil {
					return err
				}
			}
		case []any:
			for _, child := range value {
				if err := walk(child); err != nil {
					return err
				}
			}
		}
		return nil
	}
	if err := walk(schema); err != nil {
		t.Fatal(err)
	}
}

func TestStrictRejectsDuplicateKeysAndInvalidUTF8(t *testing.T) {
	if _, err := ParseTrustStore([]byte(`{"schema":"first","schema":"second"}`)); err == nil {
		t.Fatal("duplicate JSON key accepted")
	}
	envelope := produceFixture(t)
	wire, err := MarshalReceipt(envelope)
	if err != nil {
		t.Fatal(err)
	}
	invalidUTF8 := append([]byte(nil), wire...)
	invalidUTF8 = append(invalidUTF8[:len(invalidUTF8)-1], 0xff)
	invalidUTF8 = append(invalidUTF8, '}')
	if _, err := ParseEnvelope(invalidUTF8); err == nil {
		t.Fatal("invalid UTF-8 receipt accepted")
	}
}
