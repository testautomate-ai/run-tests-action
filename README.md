# TestAutomate regression — GitHub Action

Runs a TestAutomate test suite on every pull request (or push) and reports the
graded result — **passed**, **failed**, or **couldn't be judged** — as the job's
check and as one PR comment that is updated on each push.

With `mode: impact` (blast radius) it runs only the tests the PR's changes can
affect, optionally against the PR's preview deploy, and the comment says which
surfaces of the app were touched and why each test ran.

## Setup

1. In TestAutomate, **Settings → CI / API tokens → Create token**. Copy it — it
   is shown once.
2. In the GitHub repo, **Settings → Secrets and variables → Actions → New
   repository secret** named `TESTAUTOMATE_TOKEN`.
3. Add `.github/workflows/testautomate.yml`:

```yaml
name: TestAutomate regression
on: [pull_request]
permissions:
  contents: read
  pull-requests: write   # to post the results comment
jobs:
  regression:
    runs-on: ubuntu-latest
    steps:
      - uses: testautomate-ai/run-tests-action@v1
        with:
          api-url: https://your-testautomate-server
          token: ${{ secrets.TESTAUTOMATE_TOKEN }}
          app: your-app-name
```

4. To block merging on a failure, make the `regression` check required in the
   branch protection rules.

## Blast radius: test only what the PR touches

```yaml
    steps:
      - uses: actions/checkout@v4          # so the action can read .testautomate/surfaces.yml
      - uses: testautomate-ai/run-tests-action@v1
        with:
          api-url: https://your-testautomate-server
          token: ${{ secrets.TESTAUTOMATE_TOKEN }}
          app: your-app-name
          mode: impact
          preview-url: ${{ steps.deploy.outputs.preview-url }}   # optional
```

What happens on each push to the PR:

1. The action lists the PR's changed files (GitHub API — `pull-requests: read`
   is enough; `write` is only for the comment).
2. TestAutomate maps each file to a **surface** — a part of the app a person can
   see and test, like Checkout or Billing:
   - files your `.testautomate/surfaces.yml` covers are mapped exactly as it says;
   - anything else is read by TestAutomate's model against the app's surfaces,
     with a confidence. Below 50% it counts as *unmapped*.
3. Each surface maps to the tests that cover it — a test's `surfaces` field, the
   pages and skills its past runs used, its id (`app.surface.action`) or group.
4. Those tests run; the comment lists the surfaces, the files behind them, why
   each test ran, and a link to each run's evidence.

When the diff can't be mapped confidently the `fallback` decides: `full` (the
default) runs the whole suite, `smoke` adds every test tagged `smoke`, `none`
runs only what matched. A PR that changes only ignored files passes without
running anything. A diff over 300 files runs the whole suite.

### `.testautomate/surfaces.yml` (optional)

Start without it and add it where the model's mapping isn't what you want.

```yaml
app: your-app-name             # must match the action's `app`

surfaces:
  checkout:
    name: Checkout
    paths: ["apps/web/src/checkout/**", "services/orders/**"]
    urls: ["/checkout/**"]     # pages of this surface (links past runs to it)
  billing:
    paths: ["apps/web/src/billing/**"]
  shared-ui:
    paths: ["packages/ui/**"]
    affects: [checkout, billing]   # shared code: changing it tests these

ignore: ["**/*.md", "docs/**", "**/*.test.ts", ".github/**"]
always_run: [your-app-name.auth.login]
fallback: full                 # full | smoke | none
```

Globs: `**` spans folders, `*` stays within one, `{a,b}` is either, and a
pattern without a `/` matches a file name anywhere (`*.md`).

### Preview deploys

Pass the PR's preview URL as `preview-url` (usually an output of your deploy
step). Each test starts at the same path on the preview instead of the app's
own URL. So a CI token can't send the browser anywhere, the workspace owner
first sets the app's **preview URL pattern** in TestAutomate, e.g.
`https://*-acme.vercel.app` — include your project name, since
`https://*.vercel.app` would allow anyone's deploy. A preview URL that doesn't
match is refused and the check is *blocked*.

## Inputs

| Input | Default | |
|---|---|---|
| `api-url` | — | Your TestAutomate server. |
| `token` | — | The API token (keep it in a secret). |
| `app` | — | The app whose tests to run, as named on the Tests page. |
| `tests` | all | Comma-separated test ids to run instead of the whole suite. In impact mode these always run as well. |
| `mode` | `full` | `full` or `impact` (blast radius). |
| `preview-url` | — | The PR's preview deploy to test. Must match the app's preview pattern. |
| `surfaces-file` | `.testautomate/surfaces.yml` | The repo's code → surface map (impact mode). Needs `actions/checkout`. |
| `fallback` | from the file, else `full` | Impact mode, when changes can't be mapped: `full`, `smoke` or `none`. |
| `dry-run` | `false` | Impact mode: only report which tests would run. |
| `fail-on-blocked` | `false` | Also fail when tests couldn't be judged (app or runner down). |
| `timeout-minutes` | `30` | How long to wait for the suite. |
| `comment` | `true` | Post / update the PR comment. |

Outputs: `verdict` (`pass` / `fail` / `blocked`), `run-id`, and
`selected-tests` (the ids that ran, or would run with `dry-run`).

## How it decides

- **fail** — at least one test failed: the app did something wrong. The job fails.
- **blocked** — nothing failed, but something couldn't be judged, or the run
  couldn't start (no browser connected, the local runner isn't running, every
  test needs approval, a preview URL that isn't allowed). The job passes with a
  warning unless `fail-on-blocked`.
- **pass** — every test that ran passed, or (impact mode) only ignored files
  changed.

Tests still run where TestAutomate runs them: in the browser with the TestAutomate
extension, or through the local Claude runner. The token can only start
runs, plan them, and read their results.

## Try it locally

`run.sh` needs only bash, curl and jq. Outside GitHub it prints the report
instead of commenting:

```bash
TA_API_URL=http://localhost:8989 TA_TOKEN=pl_… TA_APP=demoapp ./run.sh

# Blast radius from a saved file list (the JSON GitHub's "list pull request
# files" API returns), without running anything:
TA_MODE=impact TA_DRY_RUN=true TA_CHANGES_FILE=files.json \
  TA_API_URL=http://localhost:8989 TA_TOKEN=pl_… TA_APP=demoapp ./run.sh
```
