import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

export default defineConfig({
  plugins: [react()],
  // go:embed can't reach outside its package, so the build lands next to server.go.
  build: { outDir: "../cmd/yon/internal/ui/dist", emptyOutDir: true },
  // Dev: `yon serve` on its loopback port; it trusts X-Forwarded-*, so pass a fake user.
  server: {
    proxy: {
      "/api": {
        target: process.env.YON_API ?? "http://127.0.0.1:8081",
        headers: { "X-Forwarded-User": "dev", "X-Forwarded-Groups": "yon-admins" },
      },
    },
  },
});
