// judge FILE...: whether histories of tools/history.zig are linearizable, by Porcupine.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"time"

	"github.com/anishathalye/porcupine"
)

type line struct {
	Client  int
	Op      string
	Key     string
	Value   string
	Expect  uint64
	Begin   int64
	End     *int64
	Ok      bool
	Version uint64
	Got     string
}

// Version 0: the key isn't there. Of a write whose fate is open the version is not known.
type state struct {
	value   string
	version uint64
	unknown bool
}

func step(s, in, _ interface{}) []interface{} {
	st, l := s.(state), in.(line)
	there := st.version != 0 || st.unknown
	open := l.End == nil
	is := func(v uint64) bool { return st.version == v || st.unknown && v != 0 }
	written := state{value: l.Value, version: l.Version}
	if open {
		written = state{value: l.Value, unknown: true}
	}
	none := []interface{}{}
	switch l.Op {
	case "get":
		if !l.Ok {
			if there {
				return none
			}
			return []interface{}{st}
		}
		if !there || !is(l.Version) || st.value != l.Got {
			return none
		}
		return []interface{}{state{value: st.value, version: l.Version}}
	case "set":
		// Versions only grow.
		if !open && !st.unknown && l.Version <= st.version {
			return none
		}
		if open {
			return []interface{}{st, written}
		}
		return []interface{}{written}
	case "delete":
		if open {
			return []interface{}{st, state{}}
		}
		if l.Ok != there {
			return none
		}
		return []interface{}{state{}}
	case "cas":
		if open {
			if is(l.Expect) {
				return []interface{}{st, written}
			}
			return []interface{}{st}
		}
		if l.Ok {
			if !is(l.Expect) || l.Version <= l.Expect {
				return none
			}
			return []interface{}{written}
		}
		if l.Version == l.Expect || !is(l.Version) {
			return none
		}
		return []interface{}{state{value: st.value, version: l.Version}}
	}
	panic("unknown operation")
}

func main() {
	model := porcupine.NondeterministicModel{
		Partition: func(h []porcupine.Operation) [][]porcupine.Operation {
			by := map[string][]porcupine.Operation{}
			for _, o := range h {
				k := o.Input.(line).Key
				by[k] = append(by[k], o)
			}
			var out [][]porcupine.Operation
			for _, p := range by {
				out = append(out, p)
			}
			return out
		},
		Init: func() []interface{} { return []interface{}{state{}} },
		Step: step,
	}
	bad := false
	for _, name := range os.Args[1:] {
		f, err := os.Open(name)
		if err != nil {
			panic(err)
		}
		var history []porcupine.Operation
		open := 0
		in := bufio.NewScanner(f)
		for in.Scan() {
			var l line
			if err := json.Unmarshal(in.Bytes(), &l); err != nil {
				panic(err)
			}
			end := int64(math.MaxInt64)
			if l.End != nil {
				end = *l.End
			} else {
				open++
			}
			history = append(history, porcupine.Operation{ClientId: l.Client, Input: l, Call: l.Begin, Output: nil, Return: end})
		}
		// A client goes on after a request whose fate is open: for Porcupine that is another client.
		for i := range history {
			history[i].ClientId = i
		}
		r := porcupine.CheckOperationsTimeout(model.ToModel(), history, 5*time.Minute)
		fmt.Printf("%s: %d operations, %d open: %s\n", name, len(history), open, r)
		bad = bad || r != porcupine.Ok
	}
	if bad {
		os.Exit(1)
	}
}
