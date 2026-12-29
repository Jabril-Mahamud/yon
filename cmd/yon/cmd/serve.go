package cmd

import (
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"time"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var serveAddr string

var serveCmd = &cobra.Command{
	Use:   "serve",
	Short: "Run the YON UI API (behind oauth2-proxy, in the UI pod)",
	Long: `Run the YON UI API. It trusts oauth2-proxy's X-Forwarded-* headers, so keep
--addr on 127.0.0.1: the proxy in the same pod must be the only way in.

Needs YON_IMAGE (the image deploy Jobs run) and YON_REPO (the GitOps repo they push to).
YON_TARGET=k3s builds the Jobs for the homelab k3s (host network, platforms/yon/services);
YON_TARGET=cloud for a cloud VM, passing YON_DOMAIN and YON_PLATFORM on to them.`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		srv := &internal.Server{
			Kubectl: func(stdin []byte, args ...string) ([]byte, error) {
				return internal.KubectlStdin(stdin, args...)
			},
			Image:   os.Getenv("YON_IMAGE"),
			YonRepo: os.Getenv("YON_REPO"),
			Target:  internal.Target(),
			Now:     time.Now,
		}
		if srv.Image == "" || srv.YonRepo == "" {
			return fmt.Errorf("YON_IMAGE and YON_REPO must be set")
		}
		slog.Info("yon serve", "addr", serveAddr)
		hs := &http.Server{Addr: serveAddr, Handler: srv.Handler(), ReadHeaderTimeout: 10 * time.Second}
		return hs.ListenAndServe()
	},
}

func init() {
	serveCmd.Flags().StringVar(&serveAddr, "addr", "127.0.0.1:8081", "listen address; keep it loopback, oauth2-proxy is the auth")
	rootCmd.AddCommand(serveCmd)
}
