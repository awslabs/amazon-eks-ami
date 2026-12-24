package util

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"strconv"

	"dario.cat/mergo"
)

// Merge is a wrapper around the "Merge" from dario.cat/mergo which
// automatically handles repeated conversions between raw representations of
// data and nested key-value objects
//
// dst and src can either both be of type []byte, or both will be marshalled
// into a binary representation using the provided marshaller func.
func Merge(
	dst, src any,
	marshaller func(v any) ([]byte, error),
	unmarshaller func(data []byte, v any) error,
	opts ...func(*mergo.Config),
) (map[string]interface{}, error) {
	var (
		dstBytes, srcBytes []byte
		dstMap, srcMap     map[string]interface{}
		err                error
	)
	if reflect.TypeOf(dst) == reflect.TypeOf([]byte{}) && reflect.TypeOf(src) == reflect.TypeOf([]byte{}) {
		dstBytes = reflect.ValueOf(dst).Bytes()
		srcBytes = reflect.ValueOf(src).Bytes()
	} else {
		if marshaller == nil {
			return nil, fmt.Errorf("marshaller expected.")
		}
		if dstBytes, err = marshaller(dst); err != nil {
			return nil, err
		}
		if srcBytes, err = marshaller(src); err != nil {
			return nil, err
		}
	}
	if err := unmarshaller(dstBytes, &dstMap); err != nil {
		return nil, err
	}
	if err := unmarshaller(srcBytes, &srcMap); err != nil {
		return nil, err
	}
	if len(opts) == 0 {
		opts = append(opts, mergo.WithOverride)
	}
	if err := mergo.Merge(&dstMap, &srcMap, opts...); err != nil {
		return nil, err
	}
	return dstMap, nil
}

// UnmarshalJSON is an unmarshaller for Merge that keeps integers exact.
// json.Unmarshal decodes every number as float64, which cannot hold large
// integers such as 18446744073709551615, the value of an unlimited rlimit.
func UnmarshalJSON(data []byte, v any) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if err := decoder.Decode(v); err != nil {
		return err
	}
	m, ok := v.(*map[string]interface{})
	if !ok {
		return fmt.Errorf("cannot unmarshal JSON into %T", v)
	}
	_, err := convertNumbers(*m)
	return err
}

// convertNumbers replaces every json.Number in value with an int64 or uint64 if
// it is an integer that fits, and with a float64 otherwise.
func convertNumbers(value interface{}) (interface{}, error) {
	var err error
	switch v := value.(type) {
	case map[string]interface{}:
		for key := range v {
			if v[key], err = convertNumbers(v[key]); err != nil {
				return nil, err
			}
		}
	case []interface{}:
		for i := range v {
			if v[i], err = convertNumbers(v[i]); err != nil {
				return nil, err
			}
		}
	case json.Number:
		if n, err := strconv.ParseInt(v.String(), 10, 64); err == nil {
			return n, nil
		}
		if n, err := strconv.ParseUint(v.String(), 10, 64); err == nil {
			return n, nil
		}
		return v.Float64()
	}
	return value, nil
}
