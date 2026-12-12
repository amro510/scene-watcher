# Cinema Watcher backup cron

The Cloudflare Worker checks GitHub Actions every five minutes. If the Cinema Watcher workflow is enabled and no recent run is active or successful, the Worker dispatches a run on `main`. GitHub uses the watch frequency saved from the desktop app. Stopping the GitHub workflow also prevents backup dispatches.

## Deploy

1. Sign in to [Cloudflare Workers](https://dash.cloudflare.com/?to=/:account/workers-and-pages).
2. Create a [fine-grained GitHub token](https://github.com/settings/personal-access-tokens/new) scoped to `amro510/scene-watcher` with **Actions** set to **Read and write**. Use an expiration you can renew before it lapses.
3. From the directory containing `wrangler.toml` and `backup-cron.mjs`, run these commands. Paste the GitHub token only when Wrangler prompts for the secret value.

   ```sh
   npx wrangler login
   npx wrangler deploy
   npx wrangler secret put GITHUB_DISPATCH_TOKEN
   ```

4. In Cloudflare, check the Worker's scheduled events. When it dispatches a backup, the corresponding GitHub run appears as a manual run with schedule enforcement enabled.

Both schedulers can experience delays. The backup can recover from a missed GitHub trigger while GitHub Actions is available.
