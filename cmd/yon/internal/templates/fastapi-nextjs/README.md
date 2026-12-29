# __NAME__

FastAPI + Next.js + Postgres, scaffolded by `yon new` and deployed on YON.

- `backend/`: FastAPI under `/api`, Postgres via `DATABASE_URL` (YON sets it).
- `frontend/`: Next.js at `/`, calls `/api` on the same host.

YON builds each Dockerfile into one service and routes `/` and `/api` on
`http://__NAME__.home` (k3s) or `https://__NAME__.yon.localhost` (the Kind
sandbox). Redeploy after changes, from the YON repo:

```bash
yon add <path-to-this-repo> --name __NAME__ --postgres
```

Dependencies are locked: `frontend/package-lock.json`, and
`backend/requirements.txt` compiled from `requirements.in` (the command is at
the top of the file).
