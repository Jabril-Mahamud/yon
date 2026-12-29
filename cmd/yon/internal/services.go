package internal

import (
	"cmp"
	"encoding/json"
	"fmt"
	"path"
	"sort"
	"strings"
	"time"
)

// ServiceView is one service across environments: what `yon status` prints
// and what `yon serve` will return as JSON.
type ServiceView struct {
	Name     string `json:"name"`
	Platform string `json:"platform"`
	Project  string `json:"project"`
	// dirProject is the project dir the service sits in (platforms/<p>/projects/<t>);
	// empty for platform services, whose Project is just their namespace.
	dirProject string
	Dir        string `json:"dir"`
	Namespace  string `json:"namespace"`
	// Group is the workloads' yon.dev/group label (applyGroups).
	Group     string     `json:"group,omitempty"`
	Instances []Instance `json:"instances"`
	Pods      []Pod      `json:"pods,omitempty"`
}

// Instance is the service's ArgoCD Application in one environment.
type Instance struct {
	App    string   `json:"app"`
	Env    string   `json:"env"`
	Sync   string   `json:"sync"`
	Health string   `json:"health"`
	Tags   []string `json:"tags"`
	URL    string   `json:"url,omitempty"`
	Flags  []Flag   `json:"flags,omitempty"`

	opPhase   string
	opStarted time.Time
}

// AppView is a non-service Application (addons, projects, roots).
type AppView struct {
	Name   string `json:"name"`
	Sync   string `json:"sync"`
	Health string `json:"health"`
	Flags  []Flag `json:"flags,omitempty"`
}

// Status is the whole platform as YON sees it.
type Status struct {
	Services []ServiceView `json:"services"`
	Platform []AppView     `json:"platform"`
	// Ingresses no service claims: ArgoCD, Keycloak, Grafana...
	OtherURLs map[string]string `json:"otherUrls,omitempty"`

	// labels of every namespace, for Platforms
	nsLabels map[string]map[string]string
}

type app struct {
	Metadata struct{ Name string }
	Spec     appSpec
	Status   struct {
		Sync           struct{ Status string }
		Health         struct{ Status string }
		Summary        struct{ Images []string }
		OperationState struct {
			Phase     string
			StartedAt time.Time
		}
	}
}

type appSource struct {
	Path string
	Helm struct{ ValueFiles []string }
}

// appSpec: one repo renders from source, a split one (charts here, values in
// another repo's `values` ref) from sources.
type appSpec struct {
	Source  appSource
	Sources []appSource
}

// valuesFile is the chart source's path and first values file, repo-relative.
func (s appSpec) valuesFile() (chart, file string) {
	for _, src := range append(s.Sources, s.Source) {
		if vf := src.Helm.ValueFiles; len(vf) > 0 {
			return src.Path, strings.TrimPrefix(strings.TrimPrefix(vf[0], "$values/"), "../../")
		}
	}
	return "", ""
}

type ingress struct {
	Metadata struct{ Name, Namespace string }
	Spec     struct {
		TLS   []json.RawMessage
		Rules []struct{ Host string }
	}
}

type list[T any] struct{ Items []T }

// LoadStatus reads Applications, Ingresses and YON pods from the cluster.
func LoadStatus() (Status, error) {
	return ReadStatus(func(args ...string) ([]byte, error) {
		out, err := KubectlOutput(args...)
		return []byte(out), err
	}, time.Now())
}

// ReadStatus is LoadStatus over any kubectl: `yon serve` passes its own.
func ReadStatus(kubectl func(args ...string) ([]byte, error), now time.Time) (Status, error) {
	var raw [5][]byte
	for i, args := range [][]string{
		{"-n", "argocd", "get", "applications", "-o", "json"},
		{"get", "ingress", "-A", "-o", "json"},
		{"get", "pods", "-A", "-l", "app.kubernetes.io/managed-by=yon", "-o", "json"},
		{"get", "namespaces", "-o", "json"},
		{"get", "deployments,cronjobs", "-A", "-l", "yon.dev/group", "-o", "json"},
	} {
		out, err := kubectl(args...)
		if err != nil {
			return Status{}, err
		}
		raw[i] = out
	}
	st, err := ParseStatus(raw[0], raw[1], raw[2], raw[3], now)
	if err != nil {
		return Status{}, err
	}
	return st, applyGroups(&st, raw[4])
}

// applyGroups sets each service's group from its Deployment's or CronJobs'
// yon.dev/group label (charts/yon-service), keyed by namespace + service name.
func applyGroups(st *Status, workloadsJSON []byte) error {
	var l list[struct {
		Metadata struct {
			Namespace string
			Labels    map[string]string
		}
	}]
	if err := json.Unmarshal(workloadsJSON, &l); err != nil {
		return fmt.Errorf("workloads: %w", err)
	}
	groups := map[string]string{}
	for _, w := range l.Items {
		groups[w.Metadata.Namespace+"/"+w.Metadata.Labels["app.kubernetes.io/name"]] = w.Metadata.Labels["yon.dev/group"]
	}
	for i := range st.Services {
		st.Services[i].Group = groups[st.Services[i].Namespace+"/"+st.Services[i].Name]
	}
	return nil
}

// ParseStatus joins apps, ingresses and pods into services. A service is any
// app rendering charts/yon-service from a <dir>/service.yaml; everything
// else is platform.
func ParseStatus(appsJSON, ingJSON, podsJSON, nsJSON []byte, now time.Time) (Status, error) {
	var apps list[app]
	var ings list[ingress]
	if err := json.Unmarshal(appsJSON, &apps); err != nil {
		return Status{}, err
	}
	if err := json.Unmarshal(ingJSON, &ings); err != nil {
		return Status{}, err
	}
	nsLabels, err := parseNamespaces(nsJSON)
	if err != nil {
		return Status{}, err
	}
	pods, err := ParsePods(podsJSON)
	if err != nil {
		return Status{}, err
	}
	urls := ingressURLs(ings.Items)
	byDir := map[string]*ServiceView{}
	st := Status{nsLabels: nsLabels}
	for _, a := range apps.Items {
		dir, env := serviceDir(a)
		if dir == "" {
			st.Platform = append(st.Platform, platformApp(a, now))
			continue
		}
		sv := byDir[dir]
		if sv == nil {
			sv = newServiceView(dir)
			sv.Platform, sv.Project = st.scope(sv.Namespace)
			byDir[dir] = sv
		}
		key := sv.Namespace + "/" + sv.Name
		in := instance(a, env, urls[key], now)
		// ponytail: pods come from the current context only, so only the dev
		// instance gets pod flags.
		if env == "dev" {
			sv.Pods = podsFor(pods, sv.Namespace, sv.Name)
			in.Flags = append(in.Flags, PodFlags(sv.Pods, now)...)
		}
		sv.Instances = append(sv.Instances, in)
		delete(urls, key)
	}
	for _, sv := range byDir {
		st.Services = append(st.Services, *sv)
	}
	sort.Slice(st.Services, func(i, j int) bool { return st.Services[i].Key() < st.Services[j].Key() })
	st.OtherURLs = urls
	return st, nil
}

// parseNamespaces is each namespace's labels, by name.
func parseNamespaces(nsJSON []byte) (map[string]map[string]string, error) {
	var nss list[struct {
		Metadata struct {
			Name   string
			Labels map[string]string
		}
	}]
	if err := json.Unmarshal(nsJSON, &nss); err != nil {
		return nil, err
	}
	labels := map[string]map[string]string{}
	for _, ns := range nss.Items {
		labels[ns.Metadata.Name] = ns.Metadata.Labels
	}
	return labels, nil
}

// Key sorts and disambiguates: project/name, or name for platform services.
func (s ServiceView) Key() string {
	if s.dirProject == "" {
		return s.Name
	}
	return s.dirProject + "/" + s.Name
}

// serviceDir reads the service dir off the app's value files
// (../../<dir>/service.yaml first). dev is the only environment.
func serviceDir(a app) (dir, env string) {
	chart, file := a.Spec.valuesFile()
	if chart != "charts/yon-service" || !strings.HasSuffix(file, "/service.yaml") {
		return "", ""
	}
	return path.Dir(file), "dev"
}

// scope names a namespace's platform and project from its labels. No label at
// all is YON's own (ops services, the UI), one project per namespace.
func (st Status) scope(ns string) (platform, project string) {
	l := st.nsLabels[ns]
	project = cmp.Or(l["yon.dev/project"], ns)
	platform = l["yon.dev/platform"]
	if platform == "" && l["yon.dev/project"] != "" {
		// A project namespace the chart hasn't labelled yet is its own platform
		platform = project
	}
	return cmp.Or(platform, "yon"), project
}

// newServiceView: project services live at platforms/<p>/projects/<t>/services/<svc>
// and run in the project's namespace; platform services get their own.
func newServiceView(dir string) *ServiceView {
	sv := &ServiceView{Name: path.Base(dir), Dir: dir}
	parts := strings.Split(dir, "/")
	for i, p := range parts {
		if p == "projects" && i+1 < len(parts) {
			sv.dirProject = parts[i+1]
		}
	}
	sv.Namespace = sv.Name
	if sv.dirProject != "" {
		sv.Namespace = sv.dirProject
	}
	return sv
}

func instance(a app, env, url string, now time.Time) Instance {
	in := Instance{
		App: a.Metadata.Name, Env: env, URL: url,
		Sync: a.Status.Sync.Status, Health: a.Status.Health.Status,
		Tags:      imageTags(a.Status.Summary.Images),
		opPhase:   a.Status.OperationState.Phase,
		opStarted: a.Status.OperationState.StartedAt,
	}
	in.Flags = AppFlags(in, now)
	return in
}

func platformApp(a app, now time.Time) AppView {
	in := instance(a, "", "", now)
	return AppView{Name: in.App, Sync: in.Sync, Health: in.Health, Flags: in.Flags}
}

// imageTags keeps what tells deploys apart: the tag, or a short digest.
func imageTags(images []string) []string {
	seen := map[string]bool{}
	var tags []string
	for _, img := range images {
		t := img
		if _, d, ok := strings.Cut(img, "@sha256:"); ok {
			t = "@" + d[:min(7, len(d))]
		} else if i := strings.LastIndex(img, ":"); i > strings.LastIndex(img, "/") {
			t = img[i+1:]
		}
		if !seen[t] {
			seen[t] = true
			tags = append(tags, t)
		}
	}
	return tags
}

func ingressURLs(ings []ingress) map[string]string {
	urls := map[string]string{}
	for _, i := range ings {
		if len(i.Spec.Rules) == 0 || i.Spec.Rules[0].Host == "" {
			continue
		}
		scheme := "https://"
		// tls: false is for LAN names (*.home), see charts/yon-service ingress.yaml
		if len(i.Spec.TLS) == 0 {
			scheme = "http://"
		}
		urls[i.Metadata.Namespace+"/"+i.Metadata.Name] = scheme + i.Spec.Rules[0].Host
	}
	return urls
}
