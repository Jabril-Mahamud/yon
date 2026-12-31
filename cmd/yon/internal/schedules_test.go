package internal

import (
	"encoding/json"
	"net/http"
	"testing"
)

const cronJobs = `{"items":[
{"metadata":{"name":"registry-gc","namespace":"registry"},"spec":{"schedule":"43 6 * * *"},"status":{}},
{"metadata":{"name":"scan","namespace":"media"},"spec":{"schedule":"0 7 * * *","timeZone":"Europe/London"},"status":{"lastScheduleTime":"2026-01-02T07:00:00Z","lastSuccessfulTime":"2026-01-01T07:00:09Z"}},
{"metadata":{"name":"dump","namespace":"media"},"spec":{"schedule":"30 3 * * *"},"status":{"lastScheduleTime":"2026-01-02T03:30:00Z","lastSuccessfulTime":"2026-01-02T03:30:05Z"}},
{"metadata":{"name":"import","namespace":"media"},"spec":{"schedule":"5 * * * *"},"status":{"active":[{"name":"import-1"}],"lastScheduleTime":"2026-01-02T07:05:00Z"}},
{"metadata":{"name":"old","namespace":"media"},"spec":{"schedule":"5 * * * *","suspend":true},"status":{"lastScheduleTime":"2026-01-02T07:05:00Z"}},
{"metadata":{"name":"manual","namespace":"media"},"spec":{"schedule":"0 7 1 * *"},"status":{"lastSuccessfulTime":"2026-01-02T03:30:05Z"}}
]}`

// Problem: a failed nightly job showed up nowhere in the UI.
// Fix: GET /api/schedules lists CronJobs with the last run's outcome, scoped to
// the caller's platforms like every other read.
func TestSchedules(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	statuses := func(groups string) map[string]string {
		code, body := call(t, ts, "GET", "/api/schedules", groups, "")
		var got []Schedule
		if err := json.Unmarshal([]byte(body), &got); code != http.StatusOK || err != nil {
			t.Fatalf("%s: %d %s", groups, code, body)
		}
		m := map[string]string{}
		for _, s := range got {
			m[s.Project+"/"+s.Name] = s.Status
		}
		return m
	}
	want := map[string]string{
		"registry/registry-gc": "Waiting", "media/scan": "Failed", "media/dump": "Succeeded",
		"media/import": "Running", "media/old": "Suspended", "media/manual": "Succeeded",
	}
	got := statuses("yon-admins")
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
	if got := statuses("media-viewer"); len(got) != 5 || got["registry/registry-gc"] != "" {
		t.Errorf("media-viewer sees %v", got)
	}
	if got := statuses("journalist-admin"); len(got) != 0 {
		t.Errorf("journalist-admin sees %v", got)
	}
}
