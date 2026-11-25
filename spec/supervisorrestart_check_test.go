package spec

// Exhaustive BFS checker for SupervisorRestart.tla.
//
// Child A (permanent, fails -> group restart), child B (sibling).
// Expansion set snapshotted at decision time; cancel+respawn follows.
// Strict config: B cannot complete once restart begins (reliable cancel).
// Racy config: B may complete in the window (cooperative cancel).
//
// Verifies:
//   - strict: CompletedNeverRespawned holds in every reachable state
//   - racy:   violation IS reachable (pins down the dependency on
//     reliable cancellation)

import (
	"fmt"
	"testing"
)

type srState struct {
	genA       int
	gsA        string // running | failed
	gsB        string // running | completed | cancelled
	inRestart  bool
	compB      bool
	respawnedB bool
	phase      string // stable | cancelling | spawning
}

func srKey(s srState) string {
	return fmt.Sprintf("%d|%s|%s|%v|%v|%v|%s",
		s.genA, s.gsA, s.gsB, s.inRestart, s.compB, s.respawnedB, s.phase)
}

func srInit() srState {
	return srState{genA: 1, gsA: "running", gsB: "running", phase: "stable"}
}

const srMaxGen = 3

func srNext(s srState, strict bool) []srState {
	var out []srState
	// FailA
	if s.gsA == "running" && s.phase == "stable" {
		n := s
		n.gsA = "failed"
		out = append(out, n)
	}
	// DecideRestart: snapshot expansion set
	if s.phase == "stable" && s.gsA == "failed" && s.genA < srMaxGen {
		n := s
		n.inRestart = s.gsB != "completed"
		n.phase = "cancelling"
		out = append(out, n)
	}
	// CancelB
	if s.phase == "cancelling" {
		n := s
		if n.gsB == "running" {
			n.gsB = "cancelled"
		}
		n.phase = "spawning"
		out = append(out, n)
	}
	// CompleteB: blocked mid-restart only in strict mode
	if s.gsB == "running" && (!strict || s.phase == "stable") {
		n := s
		n.compB = true
		n.gsB = "completed"
		out = append(out, n)
	}
	// SpawnNewGens
	if s.phase == "spawning" {
		n := s
		n.genA++
		n.gsA = "running"
		if s.inRestart {
			n.gsB = "running"
		}
		n.respawnedB = s.respawnedB || (s.inRestart && s.compB)
		n.inRestart = false
		n.phase = "stable"
		out = append(out, n)
	}
	return out
}

func srExplore(t *testing.T, strict bool) (states int, violationSeen, restartSeen bool) {
	t.Helper()
	seen := map[string]bool{}
	queue := []srState{srInit()}
	seen[srKey(queue[0])] = true
	for len(queue) > 0 {
		s := queue[0]
		queue = queue[1:]
		states++
		if s.respawnedB {
			violationSeen = true
		}
		if s.genA > 1 {
			restartSeen = true
		}
		for _, n := range srNext(s, strict) {
			k := srKey(n)
			if !seen[k] {
				seen[k] = true
				queue = append(queue, n)
			}
		}
	}
	return states, violationSeen, restartSeen
}

func TestSupervisorRestart_Strict(t *testing.T) {
	states, violated, restarted := srExplore(t, true)
	t.Logf("strict: %d states, violated=%v restarted=%v", states, violated, restarted)
	if violated {
		t.Fatal("strict: completed child respawned despite reliable cancel")
	}
	if !restarted {
		t.Fatal("strict: model never exercised a restart")
	}
}

func TestSupervisorRestart_Racy(t *testing.T) {
	states, violated, restarted := srExplore(t, false)
	t.Logf("racy: %d states, violated=%v restarted=%v", states, violated, restarted)
	if !violated {
		t.Fatal("racy: expected CompletedNeverRespawned violation to be reachable")
	}
}
