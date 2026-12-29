package internal

import (
	"encoding/json"
	"maps"
	"slices"
	"strconv"
	"strings"
)

// QuotaNearAt is the share of a project quota that earns a flag: past it the
// next pod is likely rejected (v2 gotcha 2).
const QuotaNearAt = 0.9

// ProjectView is one project (one namespace): its services and quota use.
type ProjectView struct {
	Name     string  `json:"name"`
	Platform string  `json:"platform"`
	Services int     `json:"services"`
	Peak     string  `json:"peak,omitempty"` // the resource closest to its limit
	PeakUse  float64 `json:"peakUse"`
	Flags    []Flag  `json:"flags,omitempty"`
	// A platform service's own namespace (platforms/<p>/services/<svc>), not a project:
	// no yon.dev/project label, no quota, nothing to deploy into.
	PlatformService bool `json:"platformService,omitempty"`
}

// PlatformView is one platform: its projects and their service count.
type PlatformView struct {
	Name     string        `json:"name"`
	Services int           `json:"services"`
	Projects []ProjectView `json:"projects"`
}

// Platforms groups projects into platforms. A project is any namespace a
// service runs in, plus any yon.dev/project-labelled one, so an empty project
// still shows. Sorted by name at both levels.
func Platforms(st Status, peaks map[string]ProjectView) []PlatformView {
	projects := map[string]*ProjectView{}
	add := func(ns string) *ProjectView {
		if pv := projects[ns]; pv != nil {
			return pv
		}
		pv := peaks[ns]
		pv.Platform, pv.Name = st.scope(ns)
		pv.PlatformService = st.nsLabels[ns]["yon.dev/project"] == ""
		projects[ns] = &pv
		return &pv
	}
	for ns, l := range st.nsLabels {
		if l["yon.dev/project"] != "" {
			add(ns)
		}
	}
	for _, sv := range st.Services {
		add(sv.Namespace).Services++
	}
	byName := map[string]*PlatformView{}
	for _, ns := range slices.Sorted(maps.Keys(projects)) {
		pv := projects[ns]
		p := byName[pv.Platform]
		if p == nil {
			p = &PlatformView{Name: pv.Platform}
			byName[pv.Platform] = p
		}
		p.Services += pv.Services
		p.Projects = append(p.Projects, *pv)
	}
	out := []PlatformView{}
	for _, name := range slices.Sorted(maps.Keys(byName)) {
		out = append(out, *byName[name])
	}
	return out
}

type quotaJSON struct {
	Metadata struct{ Namespace string }
	Status   struct{ Hard, Used map[string]string }
}

// QuotaPeaks maps namespace -> (resource, used/hard) for the fullest resource.
func QuotaPeaks(raw []byte) (map[string]ProjectView, error) {
	var l list[quotaJSON]
	if err := json.Unmarshal(raw, &l); err != nil {
		return nil, err
	}
	out := map[string]ProjectView{}
	for _, q := range l.Items {
		tv := out[q.Metadata.Namespace]
		for res, hard := range q.Status.Hard {
			h, u := Quantity(hard), Quantity(q.Status.Used[res])
			if h > 0 && u/h > tv.PeakUse {
				tv.Peak, tv.PeakUse = res, u/h
			}
		}
		if tv.PeakUse > QuotaNearAt {
			tv.Flags = []Flag{{"warn", "quota near: " + tv.Peak}}
		}
		out[q.Metadata.Namespace] = tv
	}
	return out, nil
}

var suffixes = []struct {
	s string
	m float64
}{
	{"Ki", 1 << 10}, {"Mi", 1 << 20}, {"Gi", 1 << 30}, {"Ti", 1 << 40},
	{"m", 1e-3}, {"k", 1e3}, {"M", 1e6}, {"G", 1e9}, {"T", 1e12},
}

// Quantity parses the k8s quantities quotas use (4, 320m, 16Gi). Ratios only
// need floats; unparseable is 0, which never flags.
func Quantity(q string) float64 {
	for _, sf := range suffixes {
		if n, ok := strings.CutSuffix(q, sf.s); ok {
			v, _ := strconv.ParseFloat(n, 64)
			return v * sf.m
		}
	}
	v, _ := strconv.ParseFloat(q, 64)
	return v
}
