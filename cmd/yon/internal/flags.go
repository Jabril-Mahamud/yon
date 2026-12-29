package internal

import (
	"encoding/json"
	"fmt"
	"time"
)

// Flag is an attention badge: something on a service a human should look at.
type Flag struct {
	Severity string `json:"severity"` // crit or warn
	Reason   string `json:"reason"`
}

// Thresholds before a transient state counts as stuck. Stateless on purpose:
// every rule reads its age off a k8s/ArgoCD timestamp, so the CLI and
// `yon serve` agree without remembering anything between calls.
const (
	StuckSyncAfter    = 10 * time.Minute
	PodNotReadyAfter  = 5 * time.Minute
	RecentRestartSpan = time.Hour
)

var crashReasons = map[string]bool{
	"CrashLoopBackOff": true, "ImagePullBackOff": true,
	"ErrImagePull": true, "CreateContainerConfigError": true,
}

// Pod is the part of a pod the flags and `yon status <svc>` read.
type Pod struct {
	Name          string    `json:"name"`
	Namespace     string    `json:"-"`
	Service       string    `json:"-"`
	Phase         string    `json:"phase"`
	Ready         bool      `json:"ready"`
	Restarts      int       `json:"restarts"`
	Reason        string    `json:"reason,omitempty"` // a container's waiting reason
	NotReadySince time.Time `json:"-"`
	LastRestart   time.Time `json:"-"`
}

// AppFlags reads ArgoCD state. OutOfSync with automated selfHeal shouldn't
// last, so it flags immediately (v1 gotcha 11: Healthy can mean never applied).
func AppFlags(in Instance, now time.Time) []Flag {
	var f []Flag
	switch in.Health {
	case "Degraded", "Missing":
		f = append(f, Flag{"crit", "health " + in.Health})
	}
	switch {
	case in.opPhase == "Failed" || in.opPhase == "Error":
		f = append(f, Flag{"crit", "sync " + in.opPhase})
	case in.opPhase == "Running" && now.Sub(in.opStarted) > StuckSyncAfter:
		f = append(f, Flag{"warn", "sync running " + now.Sub(in.opStarted).Round(time.Minute).String()})
	case in.Sync == "OutOfSync":
		f = append(f, Flag{"warn", "out of sync"})
	}
	return f
}

// PodFlags reads the service's pods; one flag per rule, not per pod.
func PodFlags(pods []Pod, now time.Time) []Flag {
	var crash, notReady, restarted string
	var anyNotReady, anyRestarted bool
	for _, p := range pods {
		if crashReasons[p.Reason] {
			crash = p.Reason
		}
		if !p.Ready && p.Phase != "Succeeded" && !p.NotReadySince.IsZero() && now.Sub(p.NotReadySince) > PodNotReadyAfter {
			notReady, anyNotReady = p.Name, true
		}
		if !p.LastRestart.IsZero() && now.Sub(p.LastRestart) < RecentRestartSpan {
			restarted, anyRestarted = p.Name, true
		}
	}
	var f []Flag
	if crash != "" {
		f = append(f, Flag{"crit", crash})
	}
	if anyNotReady {
		f = append(f, Flag{"warn", "pod not ready: " + notReady})
	}
	if anyRestarted {
		f = append(f, Flag{"warn", "restarted in the last hour: " + restarted})
	}
	return f
}

type podJSON struct {
	Metadata struct {
		Name, Namespace string
		Labels          map[string]string
		OwnerReferences []struct{ Kind string }
	}
	Status struct {
		Phase      string
		Conditions []struct {
			Type, Status       string
			LastTransitionTime time.Time
		}
		ContainerStatuses []struct {
			Ready        bool
			RestartCount int
			State        struct{ Waiting *struct{ Reason string } }
			LastState    struct {
				Terminated *struct{ FinishedAt time.Time }
			}
		}
	}
}

// ParsePods skips Job pods: CronJob runs come and go, they aren't the service.
func ParsePods(raw []byte) ([]Pod, error) {
	var l list[podJSON]
	if err := json.Unmarshal(raw, &l); err != nil {
		return nil, fmt.Errorf("pods: %w", err)
	}
	var pods []Pod
	for _, pj := range l.Items {
		if len(pj.Metadata.OwnerReferences) > 0 && pj.Metadata.OwnerReferences[0].Kind == "Job" {
			continue
		}
		pods = append(pods, toPod(pj))
	}
	return pods, nil
}

func toPod(pj podJSON) Pod {
	p := Pod{
		Name: pj.Metadata.Name, Namespace: pj.Metadata.Namespace,
		Service: pj.Metadata.Labels["app.kubernetes.io/name"], Phase: pj.Status.Phase,
	}
	for _, c := range pj.Status.Conditions {
		if c.Type == "Ready" {
			p.Ready = c.Status == "True"
			if !p.Ready {
				p.NotReadySince = c.LastTransitionTime
			}
		}
	}
	for _, c := range pj.Status.ContainerStatuses {
		p.Restarts += c.RestartCount
		if c.State.Waiting != nil && c.State.Waiting.Reason != "" {
			p.Reason = c.State.Waiting.Reason
		}
		if t := c.LastState.Terminated; t != nil && t.FinishedAt.After(p.LastRestart) {
			p.LastRestart = t.FinishedAt
		}
	}
	return p
}

func podsFor(pods []Pod, ns, svc string) []Pod {
	var out []Pod
	for _, p := range pods {
		if p.Namespace == ns && p.Service == svc {
			out = append(out, p)
		}
	}
	return out
}
