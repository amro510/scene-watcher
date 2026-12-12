const workflow = 'https://api.github.com/repos/amro510/scene-watcher/actions/workflows/cinema-watcher.yml';
const graceMs = 6 * 60 * 1000;

export async function checkGitHub(token, now = Date.now(), request = fetch) {
  if (!token) throw new Error('The GITHUB_DISPATCH_TOKEN secret is missing.');

  const headers = {
    Accept: 'application/vnd.github+json',
    Authorization: `Bearer ${token}`,
    'User-Agent': 'Cinema-Watcher-Backup',
    'X-GitHub-Api-Version': '2026-03-10',
  };
  async function call(url, options = {}) {
    const response = await request(url, { headers, redirect: 'error', ...options });
    if (!response.ok) throw new Error(`GitHub Actions returned HTTP ${response.status}.`);
    return response;
  }

  const { state } = await (await call(workflow)).json();
  if (state !== 'active') return 'Cloud watch is stopped.';

  const { workflow_runs: runs } = await (
    await call(`${workflow}/runs?branch=main&per_page=5`)
  ).json();
  const recent = runs.some((run) =>
    Date.parse(run.updated_at) >= now - graceMs &&
    (run.status !== 'completed' || run.conclusion === 'success')
  );
  if (recent) return 'A recent GitHub run already covers this check.';

  await call(`${workflow}/dispatches`, {
    method: 'POST',
    headers: { ...headers, 'Content-Type': 'application/json' },
    body: JSON.stringify({ ref: 'main', inputs: { preview: false, respect_schedule: true } }),
  });
  return 'Backup requested a GitHub run using the saved check frequency.';
}

export default {
  async scheduled(_event, env) {
    console.log(await checkGitHub(env.GITHUB_DISPATCH_TOKEN));
  },
};
