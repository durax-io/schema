package spec

// Exhaustive BFS checker for TaskReclaim.tla.
//
// One task, two workers. Claim (CAS) -> unconditional side effect ->
// completion write. Reclaim may fire on any claimed task (no heartbeat:
// staleness is heuristic and may hit slow-but-alive workers).
//
// Verifies:
//   - fenced config:   NoClobber holds in every reachable state
//   - unfenced config: a clobbering write IS reachable (fencing is load-bearing)
//   - both configs:    duplicate side-effect execution is reachable
//     (at-least-once semantics — fencing protects the row, not the work)

import (
	"fmt"
	"testing"
)

type trState struct {
	state     string // "open" | "claimed" | "done"
	claimedBy int    // -1 none, 0/1 worker
	phase     [2]int // 0 idle, 1 busy, 2 execed
	execs     [2]int
	writer    int // -1 none
	clobbered bool
}

func trKey(s trState) string {
	return fmt.Sprintf("%s|%d|%d%d|%d%d|%d|%v",
		s.state, s.claimedBy, s.phase[0], s.phase[1], s.execs[0], s.execs[1], s.writer, s.clobbered)
}

func trInit() trState {
	return trState{state: "open", claimedBy: -1, writer: -1}
}

func trNext(s trState, fenced bool) []trState {
	var out []trState
	for w := 0; w < 2; w++ {
		// Claim (CAS: only when open)
		if s.phase[w] == 0 && s.state == "open" {
			n := s
			n.state = "claimed"
			n.claimedBy = w
			n.phase[w] = 1
			out = append(out, n)
		}
		// Side effect: unconditional once claim held
		if s.phase[w] == 1 {
			n := s
			n.execs[w]++
			n.phase[w] = 2
			out = append(out, n)
		}
		// Completion write
		if s.phase[w] == 2 {
			n := s
			guarded := s.state == "claimed" && s.claimedBy == w
			lands := guarded || !fenced
			if lands {
				if s.state == "done" {
					n.clobbered = true
				}
				n.state = "done"
				n.writer = w
			}
			n.phase[w] = 0
			out = append(out, n)
		}
	}
	// Reclaim: any claimed task may return to open
	if s.state == "claimed" {
		n := s
		n.state = "open"
		n.claimedBy = -1
		out = append(out, n)
	}
	return out
}

func trExplore(t *testing.T, fenced bool) (states int, clobberedSeen, dupExecSeen bool) {
	t.Helper()
	seen := map[string]bool{}
	queue := []trState{trInit()}
	seen[trKey(queue[0])] = true
	for len(queue) > 0 {
		s := queue[0]
		queue = queue[1:]
		states++
		if s.clobbered {
			clobberedSeen = true
		}
		if s.execs[0]+s.execs[1] >= 2 {
			dupExecSeen = true
		}
		// cap unbounded exec growth: duplicate execution proven at 2
		if s.execs[0]+s.execs[1] > 2 {
			continue
		}
		for _, n := range trNext(s, fenced) {
			k := trKey(n)
			if !seen[k] {
				seen[k] = true
				queue = append(queue, n)
			}
		}
	}
	return states, clobberedSeen, dupExecSeen
}

func TestTaskReclaim_Fenced(t *testing.T) {
	states, clobbered, dup := trExplore(t, true)
	t.Logf("fenced: %d states, clobbered=%v dupExec=%v", states, clobbered, dup)
	if clobbered {
		t.Fatal("fenced: clobbering write reachable — fencing broken")
	}
	if !dup {
		t.Fatal("fenced: duplicate execution SHOULD be reachable (at-least-once)")
	}
}

func TestTaskReclaim_Unfenced(t *testing.T) {
	states, clobbered, _ := trExplore(t, false)
	t.Logf("unfenced: %d states, clobbered=%v", states, clobbered)
	if !clobbered {
		t.Fatal("unfenced: expected clobbering write to be reachable")
	}
}
