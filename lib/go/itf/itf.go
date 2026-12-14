// Package itf decodes Informal Trace Format (ITF) traces as produced by
// `quint run --mbt --out-itf=...` (Apalache ADR-015), including the Quint
// model-based-testing metadata `mbt::actionTaken` and `mbt::nondetPicks`.
//
// The package knows nothing about any particular model: values are decoded
// into a small generic value universe (see Value) and accessor helpers are
// provided for the shapes Quint emits.
package itf

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"os"
	"sort"
	"strings"
)

// Names of the Quint MBT metadata variables.
const (
	VarActionTaken = "mbt::actionTaken"
	VarNondetPicks = "mbt::nondetPicks"
)

// Value is a decoded ITF value. Its dynamic type is one of:
//
//	*big.Int        {"#bigint":"123"} (or a plain JSON integer)
//	string          JSON string
//	bool            JSON boolean
//	List            JSON array
//	Set             {"#set":[...]}
//	Tuple           {"#tup":[...]}
//	Map             {"#map":[[k,v],...]}
//	Record          plain JSON object (records and sum-type variants {"tag","value"})
//	Unserializable  {"#unserializable":"..."}
type Value interface{}

// List is an ITF sequence (plain JSON array).
type List []Value

// Set is an ITF set ({"#set":[...]}); element order is as in the file.
type Set []Value

// Tuple is an ITF tuple ({"#tup":[...]}). The empty tuple is Quint's unit.
type Tuple []Value

// Map is an ITF map ({"#map":[[k,v],...]}); entry order is as in the file.
type Map []MapEntry

// MapEntry is one key/value pair of a Map.
type MapEntry struct{ Key, Val Value }

// Record is an ITF record (a plain JSON object without '#'-prefixed keys).
type Record map[string]Value

// Unserializable is {"#unserializable": "..."} (e.g. infinite sets).
type Unserializable string

// Trace is a decoded ITF trace.
type Trace struct {
	// Path is the file the trace was read from ("" if parsed from memory).
	Path string
	// Meta is the top-level "#meta" object (format, source, status, ...).
	Meta map[string]any
	// Vars is the "vars" array with duplicates removed (Quint lists the mbt
	// variables twice), in first-occurrence order.
	Vars []string
	// Params is the optional "params" array.
	Params []string
	// Loop is the optional "loop" index (nil if absent).
	Loop *int
	// States are the states in order.
	States []State
}

// State is one state of a trace.
type State struct {
	// Index is "#meta.index" if present, otherwise the position in the trace.
	Index int
	// Vars maps every variable of the state (including mbt::* metadata) to its value.
	Vars map[string]Value
}

// Status returns Meta["status"] as a string ("ok", "violation", ...), or "" if absent.
func (t *Trace) Status() string {
	if t == nil || t.Meta == nil {
		return ""
	}
	s, _ := t.Meta["status"].(string)
	return s
}

// ActionTaken returns the value of mbt::actionTaken ("" if absent or not a string).
func (s State) ActionTaken() string {
	v, _ := s.Vars[VarActionTaken].(string)
	return v
}

// NondetPicks returns the nondeterministic picks of the step that produced
// this state. Only picks whose Option is Some are returned, unwrapped.
// Malformed entries are ignored.
func (s State) NondetPicks() map[string]Value {
	out := map[string]Value{}
	rec, ok := s.Vars[VarNondetPicks].(Record)
	if !ok {
		return out
	}
	for name, v := range rec {
		tag, val, ok := AsVariant(v)
		if ok && tag == "Some" {
			out[name] = val
		}
	}
	return out
}

// Get returns the value of a state variable.
func (s State) Get(name string) (Value, bool) {
	v, ok := s.Vars[name]
	return v, ok
}

// ParseFile reads and decodes an ITF trace file.
func ParseFile(path string) (*Trace, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	tr, err := Parse(b)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	tr.Path = path
	return tr, nil
}

// ParseReader decodes an ITF trace from r.
func ParseReader(r io.Reader) (*Trace, error) {
	b, err := io.ReadAll(r)
	if err != nil {
		return nil, err
	}
	return Parse(b)
}

// Parse decodes an ITF trace from JSON bytes.
func Parse(data []byte) (*Trace, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var raw struct {
		Meta   map[string]any   `json:"#meta"`
		Vars   []string         `json:"vars"`
		Params []string         `json:"params"`
		Loop   *int             `json:"loop"`
		States []map[string]any `json:"states"`
	}
	if err := dec.Decode(&raw); err != nil {
		return nil, fmt.Errorf("itf: %w", err)
	}
	if raw.States == nil {
		return nil, fmt.Errorf("itf: missing \"states\"")
	}
	tr := &Trace{Meta: raw.Meta, Params: raw.Params, Loop: raw.Loop}
	seen := map[string]bool{}
	for _, v := range raw.Vars {
		if !seen[v] {
			seen[v] = true
			tr.Vars = append(tr.Vars, v)
		}
	}
	for i, rs := range raw.States {
		st := State{Index: i, Vars: map[string]Value{}}
		for k, v := range rs {
			if k == "#meta" {
				if m, ok := v.(map[string]any); ok {
					if n, ok := m["index"].(json.Number); ok {
						if idx, err := n.Int64(); err == nil {
							st.Index = int(idx)
						}
					}
				}
				continue
			}
			dv, err := decodeValue(v)
			if err != nil {
				return nil, fmt.Errorf("itf: state %d, var %q: %w", i, k, err)
			}
			st.Vars[k] = dv
		}
		tr.States = append(tr.States, st)
	}
	return tr, nil
}

func decodeValue(v any) (Value, error) {
	switch x := v.(type) {
	case nil:
		return nil, fmt.Errorf("null is not an ITF value")
	case bool:
		return x, nil
	case string:
		return x, nil
	case json.Number:
		n, ok := new(big.Int).SetString(x.String(), 10)
		if !ok {
			return nil, fmt.Errorf("non-integer number %s", x)
		}
		return n, nil
	case []any:
		l := make(List, len(x))
		for i, e := range x {
			d, err := decodeValue(e)
			if err != nil {
				return nil, fmt.Errorf("[%d]: %w", i, err)
			}
			l[i] = d
		}
		return l, nil
	case map[string]any:
		if len(x) == 1 {
			for k, inner := range x {
				switch k {
				case "#bigint":
					s, ok := inner.(string)
					if !ok {
						return nil, fmt.Errorf("#bigint: want string, got %T", inner)
					}
					n, ok := new(big.Int).SetString(s, 10)
					if !ok {
						return nil, fmt.Errorf("#bigint: bad integer %q", s)
					}
					return n, nil
				case "#set", "#tup":
					arr, ok := inner.([]any)
					if !ok {
						return nil, fmt.Errorf("%s: want array, got %T", k, inner)
					}
					elems := make([]Value, len(arr))
					for i, e := range arr {
						d, err := decodeValue(e)
						if err != nil {
							return nil, fmt.Errorf("%s[%d]: %w", k, i, err)
						}
						elems[i] = d
					}
					if k == "#set" {
						return Set(elems), nil
					}
					return Tuple(elems), nil
				case "#map":
					arr, ok := inner.([]any)
					if !ok {
						return nil, fmt.Errorf("#map: want array, got %T", inner)
					}
					m := make(Map, len(arr))
					for i, e := range arr {
						pair, ok := e.([]any)
						if !ok || len(pair) != 2 {
							return nil, fmt.Errorf("#map[%d]: want [key, value] pair", i)
						}
						kv, err := decodeValue(pair[0])
						if err != nil {
							return nil, fmt.Errorf("#map[%d] key: %w", i, err)
						}
						vv, err := decodeValue(pair[1])
						if err != nil {
							return nil, fmt.Errorf("#map[%d] value: %w", i, err)
						}
						m[i] = MapEntry{Key: kv, Val: vv}
					}
					return m, nil
				case "#unserializable":
					s, _ := inner.(string)
					return Unserializable(s), nil
				}
			}
		}
		rec := make(Record, len(x))
		for k, e := range x {
			if strings.HasPrefix(k, "#") {
				return nil, fmt.Errorf("unknown ITF directive %q", k)
			}
			d, err := decodeValue(e)
			if err != nil {
				return nil, fmt.Errorf(".%s: %w", k, err)
			}
			rec[k] = d
		}
		return rec, nil
	default:
		return nil, fmt.Errorf("unexpected JSON value of type %T", v)
	}
}

// AsVariant interprets a Quint sum-type value {"tag": T, "value": V}.
// For nullary constructors V is the empty Tuple.
func AsVariant(v Value) (tag string, val Value, ok bool) {
	rec, isRec := v.(Record)
	if !isRec || len(rec) != 2 {
		return "", nil, false
	}
	t, isStr := rec["tag"].(string)
	if !isStr {
		return "", nil, false
	}
	val, has := rec["value"]
	if !has {
		return "", nil, false
	}
	return t, val, true
}

// IsUnit reports whether v is the empty tuple (Quint's unit value).
func IsUnit(v Value) bool {
	t, ok := v.(Tuple)
	return ok && len(t) == 0
}

// BigInt returns v as *big.Int.
func BigInt(v Value) (*big.Int, error) {
	n, ok := v.(*big.Int)
	if !ok {
		return nil, fmt.Errorf("itf: want integer, got %s", Describe(v))
	}
	return n, nil
}

// Int64 returns v as int64; it fails for non-integers and out-of-range values.
func Int64(v Value) (int64, error) {
	n, err := BigInt(v)
	if err != nil {
		return 0, err
	}
	if !n.IsInt64() {
		return 0, fmt.Errorf("itf: integer %s out of int64 range", n)
	}
	return n.Int64(), nil
}

// Str returns v as string.
func Str(v Value) (string, error) {
	s, ok := v.(string)
	if !ok {
		return "", fmt.Errorf("itf: want string, got %s", Describe(v))
	}
	return s, nil
}

// Bool returns v as bool.
func Bool(v Value) (bool, error) {
	b, ok := v.(bool)
	if !ok {
		return false, fmt.Errorf("itf: want bool, got %s", Describe(v))
	}
	return b, nil
}

// AsMap returns v as Map.
func AsMap(v Value) (Map, error) {
	m, ok := v.(Map)
	if !ok {
		return nil, fmt.Errorf("itf: want #map, got %s", Describe(v))
	}
	return m, nil
}

// AsSet returns v as Set.
func AsSet(v Value) (Set, error) {
	s, ok := v.(Set)
	if !ok {
		return nil, fmt.Errorf("itf: want #set, got %s", Describe(v))
	}
	return s, nil
}

// AsTuple returns v as Tuple.
func AsTuple(v Value) (Tuple, error) {
	t, ok := v.(Tuple)
	if !ok {
		return nil, fmt.Errorf("itf: want #tup, got %s", Describe(v))
	}
	return t, nil
}

// AsList returns v as List.
func AsList(v Value) (List, error) {
	l, ok := v.(List)
	if !ok {
		return nil, fmt.Errorf("itf: want list, got %s", Describe(v))
	}
	return l, nil
}

// AsRecord returns v as Record.
func AsRecord(v Value) (Record, error) {
	r, ok := v.(Record)
	if !ok {
		return nil, fmt.Errorf("itf: want record, got %s", Describe(v))
	}
	return r, nil
}

// StrMap returns a Map with string keys as a Go map. Duplicate or non-string
// keys are errors.
func StrMap(v Value) (map[string]Value, error) {
	m, err := AsMap(v)
	if err != nil {
		return nil, err
	}
	out := make(map[string]Value, len(m))
	for _, e := range m {
		k, err := Str(e.Key)
		if err != nil {
			return nil, fmt.Errorf("itf: map key: %w", err)
		}
		if _, dup := out[k]; dup {
			return nil, fmt.Errorf("itf: duplicate map key %q", k)
		}
		out[k] = e.Val
	}
	return out, nil
}

// Field returns a record field, with an error naming the field if missing.
func (r Record) Field(name string) (Value, error) {
	v, ok := r[name]
	if !ok {
		return nil, fmt.Errorf("itf: record has no field %q (fields: %s)", name, strings.Join(r.keys(), ","))
	}
	return v, nil
}

func (r Record) keys() []string {
	ks := make([]string, 0, len(r))
	for k := range r {
		ks = append(ks, k)
	}
	sort.Strings(ks)
	return ks
}

// Describe renders a short human-readable form of v for error messages.
func Describe(v Value) string {
	switch x := v.(type) {
	case nil:
		return "<nil>"
	case *big.Int:
		return "int " + x.String()
	case string:
		return fmt.Sprintf("string %q", x)
	case bool:
		return fmt.Sprintf("bool %v", x)
	case List:
		return fmt.Sprintf("list(len %d)", len(x))
	case Set:
		return fmt.Sprintf("#set(len %d)", len(x))
	case Tuple:
		return fmt.Sprintf("#tup(len %d)", len(x))
	case Map:
		return fmt.Sprintf("#map(len %d)", len(x))
	case Record:
		if tag, _, ok := AsVariant(x); ok {
			return "variant " + tag
		}
		return "record{" + strings.Join(x.keys(), ",") + "}"
	case Unserializable:
		return "#unserializable " + string(x)
	default:
		return fmt.Sprintf("%T", v)
	}
}
