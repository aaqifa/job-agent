# Job Agent

GitHub Actions runs this agent every 5 minutes. It checks German job boards (Bundesagentur für Arbeit, Arbeitnow, Remotive) for marketing and communications roles that fit your profile, and pushes each strong new match to your phone through **ntfy**.

- **Jobs list:** `jobs.html`. Once GitHub Pages is switched on, it's at `https://<your-username>.github.io/<repo-name>/jobs.html`
- **Run it now:** Actions tab → Job Agent → Run workflow
- **Pause it:** Actions tab → Job Agent → ⋯ → Disable workflow
- **Change filters:** edit `config.json` on GitHub (pencil icon) and commit
- **ntfy topic:** stored as the repository secret `NTFY_TOPIC` (Settings → Secrets and variables → Actions)

## Scoring
A job has to have a marketing or communications title. Senior, head-of, intern, Werkstudent and technical roles are filtered out. Points are added for:
- **+3** food / FMCG / nutrition / packaging / biotech
- **+2** sustainability
- **+2** entry level
- **+1** Referent / Specialist
- **+2** within 50 km of the home location
- **+1** remote

Jobs scoring 3 or more are pushed (`pushMinScore` in `config.json`).
