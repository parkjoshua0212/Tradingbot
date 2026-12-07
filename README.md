# Tradingbot: KOSPI paper-trading on AWS Lambda

A daily trading bot for Korean stocks on the KIS (Korea Investment & Securities) **mock** account: paper money only.
Every trading day at 09:05 KST it fetches prices, computes a 20/60-day SMA signal for 10 KOSPI stocks,
and places market orders. It runs serverless on AWS (Lambda + EventBridge Scheduler), is deployed with Terraform
from GitHub Actions, and costs about $0/month.

## Architecture

```mermaid
flowchart LR
    subgraph GH["GitHub"]
        push["push to main"] --> ci["Actions: test → terraform check<br/>→ build arm64 image"]
        ci --> ddev["deploy-dev<br/>(auto)"]
        ci --> dprod["deploy-prod<br/>(manual approval)"]
    end

    subgraph AWS["AWS (ap-northeast-2)"]
        ecr[("ECR<br/>container images")]
        sched["EventBridge Scheduler<br/>09:05 KST Mon–Fri, no retries"]
        lambda["Lambda (arm64 container)<br/>tradingbot-prod"]
        ssm[("SSM Parameter Store<br/>API keys (SecureString)")]
        s3[("S3, versioned<br/>state.json, results/*.csv")]
        ddb[("DynamoDB<br/>once-per-day claim + orders")]
        cw["CloudWatch Logs<br/>+ Errors alarm"]
        sns["SNS → email"]
    end

    kis["KIS mock API<br/>(orders, balance)"]
    krx["pykrx<br/>(daily prices)"]
    discord["Discord webhook<br/>(daily report)"]

    ddev -- "OIDC role, no stored keys" --> ecr
    dprod -- "OIDC role (prod env)" --> lambda
    ecr --> lambda
    sched --> lambda
    lambda --> ssm
    lambda <--> s3
    lambda --> ddb
    lambda --> krx
    lambda --> kis
    lambda --> discord
    lambda --> cw --> sns
```

**One run, step by step**

1. EventBridge Scheduler invokes the Lambda at 09:05 KST on weekdays (KRX holidays are skipped in code).
2. The handler loads the API keys from SSM into environment variables.
3. It claims the day in DynamoDB with a conditional put on `RUN#<date>`. If that item exists, it stops before any order
   (the Scheduler delivers at least once, so a duplicate event must not trade twice).
4. It downloads `state.json`, `last_run.txt`, `KILL` and the results CSVs from S3 into `/tmp`.
5. `trading.py` runs unchanged: fetch prices, compute signals, check the kill switches, size and place orders, poll fills.
6. It uploads the updated files to S3, writes new or changed orders to DynamoDB and sends a summary to Discord.
7. A crash or timeout raises the Lambda `Errors` metric; a CloudWatch alarm emails me through SNS.

<!-- Screenshots: add the files, then uncomment.
![Daily Discord report](docs/discord-report.png)
![GitHub Actions run: test, terraform check, deploy dev, deploy prod](docs/actions-run.png)
-->

## Design decisions

| Decision | Why |
|---|---|
| Lambda + EventBridge Scheduler | One ~35 s run a day: pay per run instead of an always-on server. |
| Container image, arm64 | The installed packages (pandas, numpy, pykrx and their dependencies) take 257 MB, over Lambda's 250 MB unzipped limit for zip deployments; Graviton is cheaper. |
| No retries (Scheduler and Lambda async) | A retried run could place orders twice. The DynamoDB claim is the backstop. |
| State in S3, not a database | The bot already keeps a small JSON ledger; a versioned bucket gives history and rollback for free. |
| DynamoDB provisioned 1/1 | Covered by the always-free tier (on-demand is not). |
| SSM SecureString with `value_wo` | Terraform creates the parameters but never stores the secret values in its state. |
| GitHub OIDC, no access keys | CI assumes short-lived roles. Prod deploys need the `prod` environment and a manual approval, and roles sit under a permissions boundary. |
| Images tagged by a content hash | Infra-only or test-only commits reuse the same image; prod promotes exactly the digest dev ran. |
| Dry run by default | Only `DRY_RUN=0` sends orders. Dev never sets it, prod sets it explicitly. |

**Safety in the bot itself:** orders only between 09:00 and 09:30 KST; kill switches on a 3 % daily loss and a 15 % drawdown;
a `KILL` file stops trading; the KIS client refuses any non-mock URL; the holiday list must cover the current year.

**Cost:** about $0/month (Lambda, DynamoDB, S3 and SSM within the free tier; ECR keeps 5 images, a few cents at most).
An AWS budget emails at $1. No NAT Gateway, RDS or always-on compute.

## Problems I solved

**1. pandas blew Lambda's 10 s init limit.** The first cold start of the container timed out before the handler ran:
the handler imported `trading` and `notifier` at module level, which pulled in pandas and pykrx during Lambda's init phase,
which has a hard 10 s limit. Fix: import them inside the handler function, so the heavy imports count against the
300 s invoke timeout instead. Init is now ~0.3 s (236–452 ms measured), and a test (`test_import_does_not_load_pandas`)
fails if pandas ever loads at import time again.

**2. The OIDC trust policy never matched.** GitHub Actions got `Not authorized to perform sts:AssumeRoleWithWebIdentity`
although the trust policy named the repo and branch. The repo uses GitHub's immutable OIDC subject, so the token's `sub` is
`repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/main`, not `repo:<owner>/<repo>:...`. I read the real format with
`gh api repos/<owner>/<repo>/actions/oidc/customization/sub` and pinned the trust to it. This is also the safer subject:
names can be freed and re-registered (a deleted or renamed account or repo), so a name-based trust could match someone
else's workflow later; numeric IDs are never reused.

**3. CI could have escalated through the bot's IAM role.** Terraform in CI has to create and edit the Lambda's role,
and "can write a role's policy and pass it to Lambda" is effectively admin: CI could grant the role `*` and run code as it.
Three controls close that:
- a **permissions boundary** (`tradingbot-boundary`) caps the bot roles at logs, their state bucket, their table and their
  parameters, whatever policy is written on them;
- CI may create or edit those roles **only with the boundary attached** (`iam:PermissionsBoundary` condition), and an
  explicit **Deny on `iam:DeleteRolePermissionsBoundary`** stops it from removing it;
- `iam:PassRole` is limited to that one role and to `lambda.amazonaws.com`. The boundary itself lives in `infra/shared`,
  which CI cannot change.

Explicit Denies also stop CI from adding a function URL or resource policy, and the prod role cannot invoke the function.

## Repository layout

```
trading.py          daily run: signals, kill switches, orders (also runs locally)
lambda_handler.py   Lambda wrapper: SSM secrets, DynamoDB claim, S3 sync
kis_client.py       KIS mock API client
backtest.py, run.py backtester and the backfill + backtest entry point
data.py             pykrx → SQLite daily prices
Dockerfile          Lambda container (Python 3.13, arm64)
infra/bootstrap     Terraform state bucket + monthly budget
infra/shared        ECR repo, GitHub OIDC deploy roles, permissions boundary
infra/modules/bot   Lambda, S3, DynamoDB, SSM, Scheduler, alarm (one copy per env)
infra/envs/dev|prod environment roots (prod adds the schedule and the alarm)
.github/workflows   CI: test, terraform fmt/validate, deploy dev, deploy prod
```

## Run locally

```
pip install -r requirements-dev.txt
python -m pytest -q
python trading.py --dry-run   # no orders, no files written (needs the KIS mock keys in .env, see .env.example)
python run.py                 # backfill + backtest (in-sample / out-of-sample tables)
python run.py --offline       # backtest from the existing DB only
python check_data.py          # compare closes by hand vs Naver; flags >±30% daily jumps
```
Edit `config.toml` for tickers, dates, `split_date`, costs, SMA windows and risk limits.

## Backtest design notes
- Signal uses closes up to day *t*; the order fills at day *t+1*'s open (no look-ahead).
- Costs: commission both sides, sell-side transaction tax, slippage against you on each fill. **Check the rates in `config.toml` against your broker and current KRX tax.**
- Backfill refetches the whole window and upserts on `(ticker, date)`: re-runs never duplicate and fill gaps. Zero-price (halted) days are skipped.
- Prices are split/capital-change adjusted (Naver, `adjusted=True`), not dividend-adjusted: returns exclude dividends.
  Changing `ADJUSTED` in `data.py` means deleting `ohlcv.db` and re-backfilling (adjusted and raw rows must not mix).
- The SMA parameters are fixed, not fitted, so "in-sample" vs "out-of-sample" is a stability check across regimes, not a train/test fit.
- Long-only, integer shares. Open positions are marked to the last close.

*Paper trading only. Not investment advice.*
