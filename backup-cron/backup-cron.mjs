const workflow = 'https://api.github.com/repos/amro510/scene-watcher/actions/workflows/cinema-watcher.yml';
const graceMs = 6 * 60 * 1000;

export function exactCairoTrigger(cron, scheduledTime) {
  const exact = /^(\d{1,2}) (\d{1,2}),(\d{1,2}) \* \* \*$/.exec(cron);
  if (!exact) return null;
  const [, minute, firstHour, secondHour] = exact.map(Number);
  const utcHours = [firstHour, secondHour];
  const hour = Array.from({ length: 24 }, (_, h) => h).find((h) =>
    utcHours.includes((h + 22) % 24) && utcHours.includes((h + 21) % 24)
  );
  if (hour === undefined) return null;
  const cairo = new Intl.DateTimeFormat('en-GB', {
    timeZone: 'Africa/Cairo', hourCycle: 'h23', hour: '2-digit', minute: '2-digit',
  }).format(new Date(scheduledTime));
  return cairo === [hour, minute].map((part) => String(part).padStart(2, '0')).join(':');
}

export async function checkGitHub(token, now = Date.now(), request = fetch, exact = false) {
  if (!token) throw new Error('The GITHUB_DISPATCH_TOKEN secret is missing.');

  const headers = {
    Accept: 'application/vnd.github+json',
    Authorization: `Bearer ${token}`,
    'User-Agent': 'Cinema-Watcher-Backup',
    'X-GitHub-Api-Version': '2026-03-10',
  };
  async function call(url, options = {}) {
    const response = await request(url, { headers, redirect: 'manual', ...options });
    if (!response.ok) {
      const stage = url.endsWith('/dispatches') ? 'dispatch' : 'read workflow';
      const body = await response.text();
      const reason = /Resource not accessible by personal access token/i.test(body)
        ? 'token lacks repository access or Actions permission'
        : /Bad credentials/i.test(body) ? 'invalid credentials'
        : /rate limit/i.test(body) ? 'rate limit'
        : /blocked|egress|policy/i.test(body) ? 'request blocked by policy'
        : /Forbidden/i.test(body) ? 'forbidden' : 'no recognized detail';
      throw new Error(`GitHub ${stage} returned HTTP ${response.status} (${reason}).`);
    }
    return response;
  }

  const { state } = await (await call(workflow)).json();
  if (state !== 'active') return 'Cloud watch is stopped.';

  if (!exact) {
    const { workflow_runs: runs } = await (
      await call(`${workflow}/runs?branch=main&per_page=5`)
    ).json();
    const recent = runs.some((run) =>
      Date.parse(run.updated_at) >= now - graceMs &&
      (run.status !== 'completed' || run.conclusion === 'success')
    );
    if (recent) return 'A recent GitHub run already covers this check.';
  }

  await call(`${workflow}/dispatches`, {
    method: 'POST',
    headers: { ...headers, 'Content-Type': 'application/json' },
    body: JSON.stringify({ ref: 'main', inputs: { preview: false, respect_schedule: true } }),
  });
  return 'Backup requested a GitHub run using the saved check frequency.';
}

export default {
  async scheduled(event, env) {
    if (event.cron === '* * * * *' || event.cron === '*/1 * * * *') {
      const interval = Number(env.CINEMA_CHECK_INTERVAL);
      if (!Number.isInteger(interval) || interval < 1 || interval > 1440) {
        throw new Error('The CINEMA_CHECK_INTERVAL binding is missing or invalid.');
      }
      if (Math.floor(event.scheduledTime / 60000) % interval !== 0) return;
      console.log(await checkGitHub(env.GITHUB_DISPATCH_TOKEN, Date.now(), fetch, true));
      return;
    }
    const exact = exactCairoTrigger(event.cron, event.scheduledTime);
    if (exact === false) return;
    console.log(await checkGitHub(env.GITHUB_DISPATCH_TOKEN, Date.now(), fetch, exact === true));
  },
};
