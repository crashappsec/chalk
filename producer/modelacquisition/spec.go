// Copyright (c) 2026, Crash Override, Inc.
//
// This file is part of Chalk
// (see https://crashoverride.com/docs/chalk)

package modelacquisition

// ParseSpec strictly decodes local producer input. Local paths are confined to
// this input type and are never copied into signed or downstream metadata.
func ParseSpec(data []byte) (*Spec, error) {
	var spec Spec
	if err := strictDecode(data, MaxReceiptBytes, &spec); err != nil {
		return nil, err
	}
	if err := validateSpec(spec); err != nil {
		return nil, err
	}
	return &spec, nil
}
