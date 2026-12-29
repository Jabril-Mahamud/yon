package internal

import (
	"testing"
	"time"
)

func TestFlags(t *testing.T) {
	now := time.Now()
	ago := func(d time.Duration) time.Time { return now.Add(-d) }
	cases := []struct {
		name string
		got  []Flag
		want string // "" = no flag, else severity
	}{
		{"healthy", AppFlags(Instance{Sync: "Synced", Health: "Healthy"}, now), ""},
		{"degraded", AppFlags(Instance{Sync: "Synced", Health: "Degraded"}, now), "crit"},
		{"out of sync", AppFlags(Instance{Sync: "OutOfSync", Health: "Healthy"}, now), "warn"},
		{"op failed", AppFlags(Instance{Sync: "OutOfSync", Health: "Healthy", opPhase: "Failed"}, now), "crit"},
		{"sync running 9m", AppFlags(Instance{Sync: "Synced", Health: "Healthy", opPhase: "Running", opStarted: ago(9 * time.Minute)}, now), ""},
		{"sync running 11m", AppFlags(Instance{Sync: "Synced", Health: "Healthy", opPhase: "Running", opStarted: ago(11 * time.Minute)}, now), "warn"},
		{"crashloop", PodFlags([]Pod{{Phase: "Running", Reason: "CrashLoopBackOff", Ready: false, NotReadySince: ago(time.Minute)}}, now), "crit"},
		{"not ready 4m", PodFlags([]Pod{{Phase: "Pending", NotReadySince: ago(4 * time.Minute)}}, now), ""},
		{"not ready 6m", PodFlags([]Pod{{Phase: "Pending", NotReadySince: ago(6 * time.Minute)}}, now), "warn"},
		{"old restart", PodFlags([]Pod{{Phase: "Running", Ready: true, Restarts: 3, LastRestart: ago(2 * time.Hour)}}, now), ""},
		{"recent restart", PodFlags([]Pod{{Phase: "Running", Ready: true, Restarts: 3, LastRestart: ago(10 * time.Minute)}}, now), "warn"},
	}
	for _, c := range cases {
		got := ""
		if len(c.got) > 0 {
			got = c.got[0].Severity
		}
		if got != c.want {
			t.Errorf("%s: want %q, got %+v", c.name, c.want, c.got)
		}
	}
}

func TestParsePodsSkipsJobs(t *testing.T) {
	raw := `{"items":[
	  {"metadata":{"name":"web-1","namespace":"web","labels":{"app.kubernetes.io/name":"web"},"ownerReferences":[{"kind":"ReplicaSet"}]},
	   "status":{"phase":"Running","conditions":[{"type":"Ready","status":"False","lastTransitionTime":"2026-11-10T00:00:00Z"}],
	   "containerStatuses":[{"restartCount":2,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]}},
	  {"metadata":{"name":"web-cron-1","namespace":"web","ownerReferences":[{"kind":"Job"}]},"status":{"phase":"Failed"}}]}`
	pods, err := ParsePods([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if len(pods) != 1 || pods[0].Service != "web" || pods[0].Restarts != 2 || pods[0].Reason != "CrashLoopBackOff" || pods[0].Ready {
		t.Errorf("got %+v", pods)
	}
}
