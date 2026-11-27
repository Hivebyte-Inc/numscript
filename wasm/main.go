// Ponte entre o interpretador oficial do Numscript e a BEAM.
//
// Lê um pedido JSON da entrada padrão, responde um JSON na saída padrão e sai.
// É compilado com GOOS=wasip1 GOARCH=wasm e executado pelo Wasmex.
//
// Operações:
//   check: só faz o parse; devolve as variáveis que o script espera.
//   deps:  contas que o script lê e escreve (para travar antes de rodar).
//   run:   executa contra os saldos e metadados informados.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"os"
	"reflect"
	"sort"
	"strings"

	"github.com/formancehq/numscript"
)

type pedido struct {
	Op       string                       `json:"op"`
	Script   string                       `json:"script"`
	Vars     map[string]string            `json:"vars"`
	Balances []saldo                      `json:"balances"`
	Meta     map[string]map[string]string `json:"meta"`
	Features []string                     `json:"features"`
}

type saldo struct {
	Account string `json:"account"`
	Asset   string `json:"asset"`
	Amount  string `json:"amount"`
}

type posicao struct {
	Line int `json:"line"`
	Col  int `json:"col"`
}

type falha struct {
	Kind    string         `json:"kind"`
	Message string         `json:"message"`
	Start   *posicao       `json:"start,omitempty"`
	End     *posicao       `json:"end,omitempty"`
	Details map[string]any `json:"details,omitempty"`
}

type dependencia struct {
	Account string `json:"account"`
	Asset   string `json:"asset"`
}

func main() {
	entrada, err := io.ReadAll(os.Stdin)
	if err != nil {
		responder(map[string]any{"ok": false, "error": falha{Kind: "Io", Message: err.Error()}})
		return
	}
	responder(atender(entrada))
}

func responder(v any) {
	_ = json.NewEncoder(os.Stdout).Encode(v)
}

func atender(entrada []byte) (resposta any) {
	// Um panic no interpretador vira erro estruturado, não um processo morto.
	defer func() {
		if r := recover(); r != nil {
			resposta = map[string]any{"ok": false, "error": falha{Kind: "Panic", Message: fmt.Sprint(r)}}
		}
	}()

	var p pedido
	if err := json.Unmarshal(entrada, &p); err != nil {
		return map[string]any{"ok": false, "error": falha{Kind: "BadRequest", Message: err.Error()}}
	}

	parse := numscript.Parse(p.Script)
	if erros := parse.GetParsingErrors(); len(erros) > 0 {
		lista := make([]falha, 0, len(erros))
		for _, e := range erros {
			lista = append(lista, descrever(e))
		}
		return map[string]any{"ok": false, "error": lista[0], "errors": lista}
	}

	ctx := context.Background()
	store, err := montarStore(p)
	if err != nil {
		return map[string]any{"ok": false, "error": falha{Kind: "BadRequest", Message: err.Error()}}
	}

	switch p.Op {
	case "check":
		return map[string]any{"ok": true, "vars": parse.GetNeededVariables()}

	case "deps":
		deps, err := parse.ResolveDependencies(ctx, numscript.VariablesMap(p.Vars), store)
		if err != nil {
			return map[string]any{"ok": false, "error": descrever(err)}
		}
		return map[string]any{
			"ok":     true,
			"reads":  ordenar(deps.AccountsReads),
			"writes": ordenar(deps.AccountsWrites),
		}

	case "run", "":
		flags := map[string]struct{}{}
		for _, f := range p.Features {
			flags[f] = struct{}{}
		}
		res, ierr := parse.RunWithFeatureFlags(ctx, numscript.VariablesMap(p.Vars), store, flags)
		if ierr != nil {
			return map[string]any{"ok": false, "error": descrever(ierr)}
		}
		postings := make([]map[string]any, 0, len(res.Postings))
		for _, ps := range res.Postings {
			postings = append(postings, map[string]any{
				"source":      ps.Source,
				"destination": ps.Destination,
				"asset":       ps.Asset,
				"amount":      ps.Amount.String(),
			})
		}
		return map[string]any{
			"ok":           true,
			"postings":     postings,
			"txMeta":       res.Metadata,
			"accountsMeta": res.AccountsMetadata,
		}
	}
	return map[string]any{"ok": false, "error": falha{Kind: "BadRequest", Message: "op desconhecida: " + p.Op}}
}

func montarStore(p pedido) (numscript.StaticStore, error) {
	var store numscript.StaticStore
	for _, s := range p.Balances {
		n, ok := new(big.Int).SetString(s.Amount, 10)
		if !ok {
			return store, fmt.Errorf("saldo inválido em %s %s: %q", s.Account, s.Asset, s.Amount)
		}
		store.Balances = append(store.Balances, numscript.BalanceRow{Account: s.Account, Asset: s.Asset, Amount: n})
	}
	for conta, chaves := range p.Meta {
		for k, v := range chaves {
			store.Meta = append(store.Meta, numscript.AccountMetadataRow{Account: conta, Key: k, Value: v})
		}
	}
	return store, nil
}

func ordenar(m map[numscript.AccountDependency]struct{}) []dependencia {
	out := make([]dependencia, 0, len(m))
	for d := range m {
		out = append(out, dependencia{Account: d.Account, Asset: d.Asset})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Account != out[j].Account {
			return out[i].Account < out[j].Account
		}
		return out[i].Asset < out[j].Asset
	})
	return out
}

// Converte o erro do interpretador em {kind, message, start, end, details}.
// kind é o nome do tipo Go (MissingFundsErr, ParserError, ...); os campos
// exportados do erro vão em details, com big.Int como string.
func descrever(err error) falha {
	f := falha{Kind: "Error", Message: err.Error()}
	var alvo any = err
	var pe numscript.ParserError
	if errors.As(err, &pe) {
		alvo = pe
	}
	t := reflect.TypeOf(alvo)
	v := reflect.ValueOf(alvo)
	if t.Kind() == reflect.Pointer {
		t, v = t.Elem(), v.Elem()
	}
	f.Kind = t.Name()
	// O tipo Range é interno do numscript: lido por reflexão.
	if m := reflect.ValueOf(alvo).MethodByName("GetRange"); m.IsValid() {
		rg := m.Call(nil)[0]
		pos := func(campo string) *posicao {
			p := rg.FieldByName(campo)
			// O parser conta linhas a partir de 0; o editor, a partir de 1.
			return &posicao{Line: int(p.FieldByName("Line").Int()) + 1, Col: int(p.FieldByName("Character").Int()) + 1}
		}
		if !rg.IsZero() {
			f.Start, f.End = pos("Start"), pos("End")
		}
	}
	if t.Kind() == reflect.Struct {
		d := map[string]any{}
		for i := 0; i < t.NumField(); i++ {
			campo := t.Field(i)
			if !campo.IsExported() || campo.Anonymous {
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
			d[lowerFirst(campo.Name)] = val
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
