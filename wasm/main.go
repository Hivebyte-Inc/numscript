// Bridge between the official Numscript interpreter and the BEAM.
//
// Built as a WASI reactor (GOOS=wasip1 GOARCH=wasm -buildmode=c-shared): the
// host instantiates the module once, calls _initialize, and then calls
// `handle` as many times as it wants. Requests and responses are JSON and go
// through the module's linear memory:
//
//	ptr := alloc(len(request))        // host writes the request at ptr
//	res := handle(ptr, len(request))  // ptr is released by handle
//	// res = response_ptr << 32 | response_len; host reads it, then free(response_ptr)
//
// Operations (field "op"):
//
//	check:   parse only; returns the variables the script expects.
//	deps:    accounts the script reads and writes (to lock them before running).
//	run:     executes against the given balances and metadata.
//	version: the numscript module version this binary was built with.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"reflect"
	"runtime/debug"
	"sort"
	"strings"
	"unsafe"

	"github.com/formancehq/numscript"
)

func main() {}

// Buffers handed to the host stay referenced here until freed, so the Go
// garbage collector does not reclaim memory the host is still reading.
var pinned = map[uint32][]byte{}

func keep(buf []byte) uint32 {
	if len(buf) == 0 {
		buf = make([]byte, 1)
	}
	ptr := uint32(uintptr(unsafe.Pointer(&buf[0])))
	pinned[ptr] = buf
	return ptr
}

//go:wasmexport alloc
func alloc(size uint32) uint32 {
	return keep(make([]byte, size))
}

//go:wasmexport free
func free(ptr uint32) {
	delete(pinned, ptr)
}

//go:wasmexport handle
func handle(ptr, length uint32) uint64 {
	request := pinned[ptr][:length]
	delete(pinned, ptr)

	response, err := json.Marshal(serve(request))
	if err != nil {
		response, _ = json.Marshal(map[string]any{"ok": false, "error": failure{Kind: "Encode", Message: err.Error()}})
	}
	out := keep(response)
	return uint64(out)<<32 | uint64(len(response))
}

type request struct {
	Op       string                       `json:"op"`
	Script   string                       `json:"script"`
	Vars     map[string]string            `json:"vars"`
	Balances []balance                    `json:"balances"`
	Meta     map[string]map[string]string `json:"meta"`
	Features []string                     `json:"features"`
}

type balance struct {
	Account string `json:"account"`
	Asset   string `json:"asset"`
	Amount  string `json:"amount"`
}

type position struct {
	Line int `json:"line"`
	Col  int `json:"col"`
}

type failure struct {
	Kind    string         `json:"kind"`
	Message string         `json:"message"`
	Start   *position      `json:"start,omitempty"`
	End     *position      `json:"end,omitempty"`
	Details map[string]any `json:"details,omitempty"`
}

type dependency struct {
	Account string `json:"account"`
	Asset   string `json:"asset"`
}

func serve(input []byte) (response any) {
	// A panic in the interpreter becomes a structured error, not a dead instance.
	defer func() {
		if r := recover(); r != nil {
			response = map[string]any{"ok": false, "error": failure{Kind: "Panic", Message: fmt.Sprint(r)}}
		}
	}()

	var req request
	if err := json.Unmarshal(input, &req); err != nil {
		return map[string]any{"ok": false, "error": failure{Kind: "BadRequest", Message: err.Error()}}
	}

	if req.Op == "version" {
		return map[string]any{"ok": true, "numscript": numscriptVersion()}
	}

	parsed := numscript.Parse(req.Script)
	if errs := parsed.GetParsingErrors(); len(errs) > 0 {
		list := make([]failure, 0, len(errs))
		for _, e := range errs {
			list = append(list, describe(e))
		}
		return map[string]any{"ok": false, "error": list[0], "errors": list}
	}

	ctx := context.Background()
	store, err := buildStore(req)
	if err != nil {
		return map[string]any{"ok": false, "error": failure{Kind: "BadRequest", Message: err.Error()}}
	}

	switch req.Op {
	case "check":
		return map[string]any{"ok": true, "vars": parsed.GetNeededVariables()}

	case "deps":
		deps, err := parsed.ResolveDependencies(ctx, numscript.VariablesMap(req.Vars), store)
		if err != nil {
			return map[string]any{"ok": false, "error": describe(err)}
		}
		return map[string]any{
			"ok":     true,
			"reads":  sorted(deps.AccountsReads),
			"writes": sorted(deps.AccountsWrites),
		}

	case "run", "":
		flags := map[string]struct{}{}
		for _, f := range req.Features {
			flags[f] = struct{}{}
		}
		res, ierr := parsed.RunWithFeatureFlags(ctx, numscript.VariablesMap(req.Vars), store, flags)
		if ierr != nil {
			return map[string]any{"ok": false, "error": describe(ierr)}
		}
		postings := make([]map[string]any, 0, len(res.Postings))
		for _, p := range res.Postings {
			postings = append(postings, map[string]any{
				"source":      p.Source,
				"destination": p.Destination,
				"asset":       p.Asset,
				"amount":      p.Amount.String(),
			})
		}
		return map[string]any{
			"ok":           true,
			"postings":     postings,
			"txMeta":       res.Metadata,
			"accountsMeta": res.AccountsMetadata,
		}
	}
	return map[string]any{"ok": false, "error": failure{Kind: "BadRequest", Message: "unknown op: " + req.Op}}
}

func numscriptVersion() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range info.Deps {
			if dep.Path == "github.com/formancehq/numscript" {
				return dep.Version
			}
		}
	}
	return "unknown"
}

func buildStore(req request) (numscript.StaticStore, error) {
	var store numscript.StaticStore
	for _, b := range req.Balances {
		n, ok := new(big.Int).SetString(b.Amount, 10)
		if !ok {
			return store, fmt.Errorf("invalid balance for %s %s: %q", b.Account, b.Asset, b.Amount)
		}
		store.Balances = append(store.Balances, numscript.BalanceRow{Account: b.Account, Asset: b.Asset, Amount: n})
	}
	for account, keys := range req.Meta {
		for k, v := range keys {
			store.Meta = append(store.Meta, numscript.AccountMetadataRow{Account: account, Key: k, Value: v})
		}
	}
	return store, nil
}

func sorted(m map[numscript.AccountDependency]struct{}) []dependency {
	out := make([]dependency, 0, len(m))
	for d := range m {
		out = append(out, dependency{Account: d.Account, Asset: d.Asset})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Account != out[j].Account {
			return out[i].Account < out[j].Account
		}
		return out[i].Asset < out[j].Asset
	})
	return out
}

// describe turns an interpreter error into {kind, message, start, end, details}.
// kind is the Go type name (MissingFundsErr, ParserError, ...); the exported
// fields of the error go into details, with big.Int as a string.
func describe(err error) failure {
	f := failure{Kind: "Error", Message: err.Error()}
	var target any = err
	var pe numscript.ParserError
	if errors.As(err, &pe) {
		target = pe
	}
	t := reflect.TypeOf(target)
	v := reflect.ValueOf(target)
	if t.Kind() == reflect.Pointer {
		t, v = t.Elem(), v.Elem()
	}
	f.Kind = t.Name()
	// The Range type is internal to numscript: read it through reflection.
	if m := reflect.ValueOf(target).MethodByName("GetRange"); m.IsValid() {
		rg := m.Call(nil)[0]
		pos := func(field string) *position {
			p := rg.FieldByName(field)
			// The parser counts lines from 0; editors count from 1.
			return &position{Line: int(p.FieldByName("Line").Int()) + 1, Col: int(p.FieldByName("Character").Int()) + 1}
		}
		if !rg.IsZero() {
			f.Start, f.End = pos("Start"), pos("End")
		}
	}
	if t.Kind() == reflect.Struct {
		d := map[string]any{}
		for i := 0; i < t.NumField(); i++ {
			field := t.Field(i)
			if !field.IsExported() || field.Anonymous {
				continue
			}
			val := v.Field(i).Interface()
			switch x := val.(type) {
			case big.Int:
				val = x.String()
			case *big.Int:
				if x != nil {
					val = x.String()
				}
			case error:
				val = x.Error()
			}
			d[lowerFirst(field.Name)] = val
		}
		if len(d) > 0 {
			f.Details = d
		}
	}
	return f
}

func lowerFirst(s string) string {
	if s == "" {
		return s
	}
	return strings.ToLower(s[:1]) + s[1:]
}
