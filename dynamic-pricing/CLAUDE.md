# Claude session notes

Read `CODEBASE_GUIDE.md` first — it is the orientation for this codebase
(what the app does, where every piece lives, how a request flows, where to
change what, and the gotchas). The `README.md` holds the design reasoning.

Quick facts:
- Run everything in Docker from this directory:
  `docker compose up -d --build`, then
  `docker compose exec interview-dev ./bin/rails test` (the gate — keep it green).
- Host Ruby is too old; never run rails/bundler on the host.
- Restart the app container after touching `config/initializers/`.
- The real rate-api container fails on purpose (stalls, fake-success bodies,
  500s) and allows 1,000 calls/day (restart it to reset). Tests must fake it.
