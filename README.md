# Product Loop regression — GitHub Action

Runs a Product Loop test suite on every pull request (or push) and reports the
graded result — **passed**, **failed**, or **couldn't be judged** — as the job's
check and as one PR comment that is updated on each push.

## Setup

1. In Product Loop, **Settings → CI / API tokens → Create token**. Copy it — it
   is shown once.
2. In the GitHub repo, **Settings → Secrets and variables → Actions → New
   repository secret** named `PRODUCT_LOOP_TOKEN`.
3. Add `.github/workflows/product-loop.yml`:

```yaml
name: Product Loop regression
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
          api-url: https://your-product-loop-server
          token: ${{ secrets.PRODUCT_LOOP_TOKEN }}
          app: your-app-name
```

4. To block merging on a failure, make the `regression` check required in the
   branch protection rules.

## Inputs

| Input | Default | |
|---|---|---|
| `api-url` | — | Your Product Loop server. |
| `token` | — | The API token (keep it in a secret). |
| `app` | — | The app whose tests to run, as named on the Tests page. |
| `tests` | all | Comma-separated test ids to run instead of the whole suite. |
| `fail-on-blocked` | `false` | Also fail when tests couldn't be judged (app or runner down). |
| `timeout-minutes` | `30` | How long to wait for the suite. |
| `comment` | `true` | Post / update the PR comment. |

Outputs: `verdict` (`pass` / `fail` / `blocked`) and `run-id`.

## How it decides

- **fail** — at least one test failed: the app did something wrong. The job fails.
- **blocked** — nothing failed, but something couldn't be judged, or the run
  couldn't start (no browser connected, the local runner isn't running, every
  test needs approval). The job passes with a warning unless `fail-on-blocked`.
- **pass** — every test that ran passed.

Tests still run where Product Loop runs them: in the browser with the Product
Loop extension, or through the local Claude runner. The token can only start
runs and read their results.

## Try it locally

`run.sh` needs only bash, curl and jq. Outside GitHub it prints the report
instead of commenting:

```bash
PL_API_URL=http://localhost:8989 PL_TOKEN=pl_… PL_APP=demoapp ./run.sh
```
