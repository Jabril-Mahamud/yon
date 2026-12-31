package internal

import (
	"cmp"
	"encoding/json"
	"net/http"
	"slices"
	"time"
)

// Schedule is one CronJob, as the API lists it.
type Schedule struct {
	Name        string    `json:"name"`
	Namespace   string    `json:"namespace"`
	Platform    string    `json:"platform"`
	Project     string    `json:"project"`
	Cron        string    `json:"cron"`
	TimeZone    string    `json:"timeZone,omitempty"`
	Status      string    `json:"status"` // Failed, Running, Succeeded, Suspended, Waiting (no run yet)
	LastRun     time.Time `json:"lastRun,omitzero"`
	LastSuccess time.Time `json:"lastSuccess,omitzero"`
}

type cronJobJSON struct {
	Metadata struct{ Name, Namespace string }
	Spec     struct {
		Schedule, TimeZone string
		Suspend            bool
	}
	Status struct {
		Active             []struct{ Name string }
		LastScheduleTime   time.Time
		LastSuccessfulTime time.Time
	}
}

// scheduleStatus needs no Jobs: a finished run that isn't followed by a success
// failed, and that outlives the Job's own cleanup.
func scheduleStatus(c cronJobJSON) string {
	switch last, ok := c.Status.LastScheduleTime, c.Status.LastSuccessfulTime; {
	case len(c.Status.Active) > 0:
		return "Running"
	case c.Spec.Suspend:
		return "Suspended"
	case last.IsZero() && ok.IsZero():
		return "Waiting"
	case ok.Before(last):
		return "Failed"
	}
	return "Succeeded"
}

// schedules is the CronJobs on the caller's platforms, by project and name.
func (s *Server) schedules(w http.ResponseWriter, r *http.Request) {
	raw, err := s.get("get", "cronjobs", "-A", "-o", "json")
	if err != nil {
		s.fail(w, err)
		return
	}
	var cs list[cronJobJSON]
	if err := json.Unmarshal(raw, &cs); err != nil {
		s.fail(w, err)
		return
	}
	nsRaw, err := s.get("get", "namespaces", "-o", "json")
	if err != nil {
		s.fail(w, err)
		return
	}
	labels, err := parseNamespaces(nsRaw)
	if err != nil {
		s.fail(w, err)
		return
	}
	out := []Schedule{}
	for _, c := range cs.Items {
		platform, project := Status{nsLabels: labels}.scope(c.Metadata.Namespace)
		if !sees(r, platform) {
			continue
		}
		out = append(out, Schedule{
			Name: c.Metadata.Name, Namespace: c.Metadata.Namespace, Platform: platform, Project: project,
			Cron: c.Spec.Schedule, TimeZone: c.Spec.TimeZone, Status: scheduleStatus(c),
			LastRun: c.Status.LastScheduleTime, LastSuccess: c.Status.LastSuccessfulTime,
		})
	}
	slices.SortFunc(out, func(a, b Schedule) int {
		return cmp.Or(cmp.Compare(a.Project, b.Project), cmp.Compare(a.Name, b.Name))
	})
	writeJSON(w, http.StatusOK, out)
}
