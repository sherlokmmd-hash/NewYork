# Clean-IP Panel — Railway deployment on NewYork

This complete Railway-ready project is stored in this folder of the existing `NewYork` repository:

`7 color themes, Top-50 clean-IP preset, bulk IP quick actions, PasarGuard channel rewrite`

The existing files at the repository root are preserved. To deploy this app from Railway, set the service **Root Directory** to the folder above so Railway reads this folder's `Dockerfile` and `railway.json`.

## Before the first deploy

1. In Railway, connect the `NewYork` GitHub repository and set its Root Directory to the folder above.
2. Add a Railway **Volume** mounted at `/var/lib/pasarguard` so the panel database and generated node secrets persist across redeploys.
3. Add the required service variable `OWNER_PASSWORD` with a unique, randomly generated secret of at least 20 characters. Do not put its value in GitHub. `OWNER_USERNAME` is optional and defaults to `admin`.
4. Deploy, generate a Railway domain, and check `/healthz` and the service logs.
5. Sign in with the configured owner username and secret. Owner reset keys are not printed to logs by default.

## Optional reseller

The demo reseller is off by default. To enable it intentionally, set `DEMO_RESELLER=on`, choose `RESELLER_USERNAME`, and provide a unique `RESELLER_PASSWORD` of at least 20 characters through Railway Variables.

## Security

- No owner or reseller password is embedded in this project.
- Panel mode refuses to start if the owner secret is missing or too short.
- Use the panel only on infrastructure and destinations you own or are authorized to administer.
- Railway usage and any billing are controlled by the Railway account and plan.
