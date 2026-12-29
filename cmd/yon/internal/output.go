package internal

import (
	"encoding/json"
	"fmt"
	"io"
	"sort"
	"strings"
	"text/tabwriter"
)

// WriteJSON is `-o json`: the same structs `yon serve` will return.
func WriteJSON(w io.Writer, v any) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}

// WriteStatus prints one row per service instance, then platform apps that
// need attention, then URLs no service claims.
func WriteStatus(out io.Writer, st Status, project string) {
	w := tabwriter.NewWriter(out, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "SERVICE\tENV\tSYNC\tHEALTH\tTAG\tURL\tFLAGS")
	for _, s := range st.Services {
		if project != "" && s.Project != project {
			continue
		}
		for _, in := range s.Instances {
			fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", s.Key(), in.Env, dash(in.Sync), dash(in.Health),
				dash(strings.Join(in.Tags, ",")), dash(in.URL), dash(flagText(in.Flags)))
		}
	}
	w.Flush()
	if project != "" {
		return
	}
	writePlatform(out, st.Platform)
	writeURLs(out, st.OtherURLs)
}

// WriteServiceStatus is `yon status <svc>`: instances, then the dev pods.
func WriteServiceStatus(out io.Writer, s ServiceView) {
	fmt.Fprintf(out, "%s  (dir %s, namespace %s)\n\n", s.Key(), s.Dir, s.Namespace)
	w := tabwriter.NewWriter(out, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "ENV\tAPP\tSYNC\tHEALTH\tTAG\tURL\tFLAGS")
	for _, in := range s.Instances {
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", in.Env, in.App, dash(in.Sync), dash(in.Health),
			dash(strings.Join(in.Tags, ",")), dash(in.URL), dash(flagText(in.Flags)))
	}
	w.Flush()
	fmt.Fprintln(out)
	w = tabwriter.NewWriter(out, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "POD\tPHASE\tREADY\tRESTARTS\tREASON")
	for _, p := range s.Pods {
		fmt.Fprintf(w, "%s\t%s\t%t\t%d\t%s\n", p.Name, p.Phase, p.Ready, p.Restarts, dash(p.Reason))
	}
	w.Flush()
}

// writePlatform lists addons only when something is wrong: when it's all
// green, thirty Synced/Healthy rows bury the services.
func writePlatform(out io.Writer, apps []AppView) {
	ok := 0
	w := tabwriter.NewWriter(out, 0, 4, 2, ' ', 0)
	header := false
	for _, a := range apps {
		if len(a.Flags) == 0 {
			ok++
			continue
		}
		if !header {
			fmt.Fprintln(w, "\nPLATFORM\tSYNC\tHEALTH\tFLAGS")
			header = true
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\n", a.Name, dash(a.Sync), dash(a.Health), flagText(a.Flags))
	}
	w.Flush()
	fmt.Fprintf(out, "\nplatform: %d/%d apps healthy\n", ok, len(apps))
}

func writeURLs(out io.Writer, urls map[string]string) {
	if len(urls) == 0 {
		return
	}
	refs := make([]string, 0, len(urls))
	for r := range urls {
		refs = append(refs, r)
	}
	sort.Strings(refs)
	w := tabwriter.NewWriter(out, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "\nOTHER INGRESS\tURL")
	for _, r := range refs {
		fmt.Fprintf(w, "%s\t%s\n", r, urls[r])
	}
	w.Flush()
}

func flagText(fs []Flag) string {
	parts := make([]string, len(fs))
	for i, f := range fs {
		parts[i] = f.Severity + ": " + f.Reason
	}
	return strings.Join(parts, "; ")
}
