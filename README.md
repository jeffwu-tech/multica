<div align="center">

<picture>
  <source media="(prefers-reduced-motion: reduce) and (prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/assets/logo-light.svg">
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.gif">
  <img alt="Multica" src="docs/assets/logo-light.gif" width="240">
</picture>

**The team workspace for your coding agents.**

Multica connects Antigravity, Claude Code, Codex, and the other coding agents your team already
uses to one shared board. Assign issues, run recurring checks in the background, and review every
diff together — on your own machines or in the cloud. Source-available, self-hostable, no vendor
lock-in.

[![CI](https://github.com/multica-ai/multica/actions/workflows/ci.yml/badge.svg)](https://github.com/multica-ai/multica/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/multica-ai/multica?style=flat)](https://github.com/multica-ai/multica/releases)
[![GitHub stars](https://img.shields.io/github/stars/multica-ai/multica?style=flat)](https://github.com/multica-ai/multica/stargazers)
[![Discord](https://img.shields.io/badge/Discord-Join-5865F2?logo=discord&logoColor=white)](https://discord.gg/W8gYBn226t)

<p align="center">
  <a href="https://www.star-history.com/multica-ai/multica">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/badge?repo=multica-ai/multica&amp;type=rank&amp;theme=dark" />
      <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/badge?repo=multica-ai/multica&amp;type=rank" />
      <img alt="Star History Rank" src="https://api.star-history.com/badge?repo=multica-ai/multica&amp;type=rank" />
    </picture>
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/badge?repo=multica-ai/multica&amp;type=trending&amp;theme=dark" />
      <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/badge?repo=multica-ai/multica&amp;type=trending" />
      <img alt="GitHub Trending Repository of the Day" src="https://api.star-history.com/badge?repo=multica-ai/multica&amp;type=trending" />
    </picture>
  </a>
</p>

[Website](https://multica.ai) · [Docs](https://multica.ai/docs) · [Quickstart](https://multica.ai/docs/cloud-quickstart) · [Download](https://multica.ai/download) · [Vision](VISION.md) · [Self-Hosting](SELF_HOSTING.md) · [Discord](https://discord.gg/W8gYBn226t) · [X](https://x.com/MulticaAI)

**English | [简体中文](README.zh.md) | [日本語](README.ja.md) | [Português (Brasil)](README.pt-BR.md)**

</div>

<p align="center">
  <img src="apps/docs/public/images/docs/workspace-overview.webp" alt="A Multica board where agents and their human teammates are moving work across columns" width="100%">
</p>

<p align="center">
  <sub><em>Where humans and AI agents ship as one team.</em></sub>
</p>

---

## About this branch: self-host from source and migrate agents

This branch (`feat/shared-issue-worktree`) adds daemon changes that the official release images
and CLI do not have, such as one shared worktree per issue in `local_directory` worktree mode.
To run them, build every component from this branch with two Windows scripts:

| Script | Purpose |
| --- | --- |
| [`scripts/multica-agents.ps1`](scripts/multica-agents.ps1) | Export a workspace's projects, agents, skills and autopilots to JSON, and re-create them in another workspace. |
| [`scripts/install-selfhost-from-source.ps1`](scripts/install-selfhost-from-source.ps1) | Clone this branch, build the server, web app and `multica.exe`, start them, sign in, and import an export. |
| [`scripts/multica-data.ps1`](scripts/multica-data.ps1) | Back up all server data (database and uploads), or replace a server's data with a backup. |

### 1. Export from the old machine

```powershell
pwsh .\scripts\multica-agents.ps1 -Export -Path .\agents.json -IncludeSecrets
```

Add `-MulticaProfile <name>` if your CLI uses a named profile. This writes:

- `agents.json`: projects, agents (with avatars), skills and autopilots. Workspace IDs inside
  instructions and prompts become name placeholders such as `{{agent:<name>}}`, which are replaced
  with the new IDs on import.
- `agents.secrets.json`: each agent's custom environment variables and MCP config. Keep it
  private, never commit it, and delete it after the migration.

The built-in Mika agent is not exported; the new workspace creates its own.

### 2. Prepare the new machine

- 64-bit Windows with Docker Desktop running (`docker compose` v2) and network access to Docker Hub.
- Git, and PowerShell 7 (`winget install --id Microsoft.PowerShell`) for the import step.
- The agent CLIs your agents use (Claude Code, Codex, Copilot, ...), installed and signed in.
- The repositories that your projects' local directories point to, cloned at the same paths.

### 3. Install and import

Copy `agents.json` and `agents.secrets.json` from step 1 to the new machine over a private channel
(not through this public repository). Put them in one folder, for example `C:\multica-migrate`, and
run the commands below from that folder; they download the installer next to the two files:

```powershell
$url = 'https://raw.githubusercontent.com/jeffwu-tech/multica/feat/shared-issue-worktree/scripts/install-selfhost-from-source.ps1'
Invoke-WebRequest $url -OutFile .\install-selfhost-from-source.ps1
powershell -ExecutionPolicy Bypass -File .\install-selfhost-from-source.ps1 `
    -WorktreeBranchPrefix <PREFIX> -DevVerificationCode <6-digit code> -AgentsSpec .\agents.json
```

The installer:

1. Clones this branch into `C:\git\GitHub\multica`. An existing checkout is reused: it fetches from
   the remote that points at this fork (adding a `fork` remote if needed) and refuses to discard
   local changes or unpushed commits unless you pass `-Force`.
2. Creates `.env` with random secrets and telemetry turned off. With `-DevVerificationCode`, it also
   sets a fixed login code, so step 5 signs in with that code instead of one read from the backend log.
3. Builds the backend and web images from the checkout and starts the Docker Compose stack.
4. Builds `multica.exe` inside Docker (no local Go needed) and installs it to `%USERPROFILE%\.multica\bin`.
5. Sets `MULTICA_WORKTREE_SHARE_PER_ISSUE=true` and `MULTICA_WORKTREE_BRANCH_PREFIX=<PREFIX>` (plus
   `MULTICA_WORKTREE_AGENTS` with `-WorktreeAgents`) as user
   environment variables, then runs `multica setup self-host` to sign in and start the daemon. On a
   fresh server, setup opens the web page to create the first workspace and waits until you do.
6. With `-AgentsSpec`: picks the workspace, waits for this machine's runtimes, and runs
   `scripts\multica-agents.ps1` from the checkout. `agents.secrets.json` is picked up automatically
   from the same folder.

| Parameter | Meaning |
| --- | --- |
| `-WorktreeBranchPrefix` | Prefix for shared issue branches, e.g. `JWU` gives `JWU/<work item>`. Required on the first install; reused afterwards. |
| `-WorktreeAgents` | Comma-separated agent names that get a worktree, e.g. `cw-coder`; other agents run without a checkout. Kept when omitted; `''` clears it. |
| `-AgentsSpec` | Export file to import. |
| `-WorkspaceId` | Workspace (ID or slug) to import into when the account has several. |
| `-PauseAutopilots` | Create autopilots paused, so they do not run on both machines during the move. |
| `-DevVerificationCode` | Fixed 6-digit login code (sets `APP_ENV=development`). Only for servers nobody else can reach. |
| `-RepoUrl`, `-Branch`, `-InstallDir` | Build from a different fork, branch or folder. |
| `-SkipSetup` | Skip sign-in, daemon start and import. |
| `-Force` | Discard local changes or unpushed commits in the checkout. |

Both scripts are safe to re-run: existing projects, agents, skills and autopilots are skipped.
Preview an import with `pwsh .\scripts\multica-agents.ps1 -Path .\agents.json -WhatIf`.

Not migrated: issues, run history, chat sessions, member or team invocation permissions,
Composio allow-lists, project priority and workflows, and webhook trigger URLs (webhook triggers
get a new URL). Projects keep their exported local paths, so clone each repository to the same
path on the new machine; the import warns about any path that does not exist yet.

### Move all data instead

To move everything, including issues, comments, run history, chat and attachments, copy the
whole server instead of importing agents. Install with `-SkipSetup` (no `-AgentsSpec`), then:

```powershell
# Old machine: writes multica-backup-<time>\ (database dump, uploads, backup.json)
pwsh .\scripts\multica-data.ps1 -Backup -Path "$env:OneDrive\multica-backups"

# New machine, after the folder has synced: replaces ALL data on this server
pwsh .\scripts\multica-data.ps1 -Restore -Path "$env:OneDrive\multica-backups\multica-backup-<time>"
```

Restore first saves the current data to `%LOCALAPPDATA%\multica-backups\pre-restore-<time>`, and
refuses a backup made by newer code than the checkout unless `-Force` is passed. Afterwards, run
`multica setup self-host` to sign in again, re-bind each agent to this machine's runtime with
`multica agent update <agent-id> --runtime-id <id>`, and pause autopilots on the old server.
Only one machine should serve the data at a time; never share the Docker disk image between machines.

### Update, logs and stop

- **Update:** re-run the installer; it pulls the branch, rebuilds and restarts everything. Data stays in the Docker volume.
- **Logs:** `docker compose -f docker-compose.selfhost.yml -f docker-compose.selfhost.build.yml logs -f backend`, from `C:\git\GitHub\multica`.
- **Stop:** the same command with `down`; data is kept.
- **Daemon:** use the standalone `multica daemon start | stop | status`. Multica Desktop runs its own
  bundled CLI, which does not include this branch's daemon changes.

---

## What is Multica?

You already run Antigravity, Claude Code, Codex, and other coding agents. Each one lives in its own terminal
tab, forgets everything when the session ends, and leaves you re-explaining the same context for
the fourth time today. The more agents you add, the more of your day goes to babysitting them.

Multica puts those agents and your teammates in one workspace. An agent gets assigned an issue,
picks it up on its own, works on a runtime you control, comments as it goes, and hands the result
back for review. The intent, the run, the decisions, and the diff stay connected to the same
issue — so nobody reconstructs context, and nothing ships without a human saying so.

### When to use Multica

Multica fits when:

- **Several people share the same agents** and need to control who can run each one, see what each
  is working on, and review what it delivers. See
  [Share an agent pool across a team](https://multica.ai/docs/team-agent-pool).
- **Your team mixes agent CLIs** — Antigravity for some, Claude Code, Codex, or Cursor for others —
  and wants one board for all of them instead of one app per vendor.
- **Agents should run on machines you control** — laptops, build servers, VMs — with the tool
  logins you already pay for, and Multica itself can be self-hosted.
- **Work repeats** — triage, audits, dependency bumps — and should run on a schedule or webhook.

It's probably not what you need when:

- You're one developer running a few agents side by side and want a diff viewer and terminal per
  task: a local worktree manager fits better.
- You want a single vendor's closed cloud agent with no shared team board or mix of coding tools.
- Planning is the center of your process: Multica has projects, workflows, and Gantt views, but no
  sprints, cycles, or roadmaps.

How it compares: [Linear and Jira](https://multica.ai/docs/compare/linear-jira) ·
[OpenHands, Devin, and Factory](https://multica.ai/docs/compare/openhands-devin-factory) ·
[Conductor, Claude Squad, Orca, and Beads](https://multica.ai/docs/compare/worktree-managers)

---

## Build the team.

*Antigravity, Claude Code, Codex, Cursor — you don't pick one. Connect them all.*

<p align="center">
  <img src="docs/assets/readme/team.webp" alt="An agent's page in Multica: Builder is online and working on an issue, next to its recent runs, runtime, and success rate" width="100%">
</p>

- **[The agent CLIs you already use](#supported-agent-clis-31) →** Antigravity, Claude Code, Codex, Cursor, Copilot, OpenCode, and more.
- **[Agents as teammates](https://multica.ai/docs/agents) →** Give each one a name, a provider, and a runtime — they show up on the board like anyone else.
- **[Squads](https://multica.ai/docs/squads) →** Put agents and people on one team; the leader routes the work.
- **[Skills](https://multica.ai/docs/skills) →** Turn a solved problem into a playbook every agent reuses.
- **[Your own runtime](https://multica.ai/docs/daemon-runtimes) →** Their desk is your machine — a daemon on your laptop or cloud box. Code never leaves it.

## Hand off the work.

*It starts as three rough sentences in an issue. It ends as a pull request.*

<p align="center">
  <img src="docs/assets/readme/issue.webp" alt="An issue handed to an agent: Frontend opened a pull request, asked the Reviewer agent for a review, and moved the issue to In Review" width="100%">
</p>

- **[Assign an issue](https://multica.ai/docs/assigning-issues) →** Pick an agent as assignee the way you'd pick a colleague — it takes the work from there.
- **[Autopilots](https://multica.ai/docs/autopilots) →** Run standups, audits, and reports on a cron — nobody to remind.
- **[Chat](https://multica.ai/docs/chat) →** Ask your workspace a question, or start work without filing anything.
- **[Projects](https://multica.ai/docs/projects) →** Group work and attach the repos and docs agents need as context.

## Stay in the loop.

*Which agent touched this? What did it run? What did it cost? Open the run.*

<p align="center">
  <img src="docs/assets/readme/run.webp" alt="A live run transcript: every tool call and command, timestamped, with a failing test's output open" width="100%">
</p>

- **[Execution log](https://multica.ai/docs/tasks) →** Replay every tool call, command, and error, timestamped.
- **[Steer a running agent](https://multica.ai/docs/providers#steer-a-running-run) →** Reply while it works and the message lands in the current run, not the next one. Claude Code, Codex, Cursor Agent, Grok, Hermes, Kiro, MiniMax Code, Pi, and Antigravity today.
- **Usage analytics →** See what each run cost, per agent and per issue.
- **[Review gates](https://multica.ai/docs/issues) →** Work lands in review, not in main. You decide what ships.
- **[Inbox](https://multica.ai/docs/inbox) →** Get pinged when an agent needs a call, not for every step.
- **[Retries and timeouts](https://multica.ai/docs/tasks#failures-and-automatic-retries) →** Failed runs retry on their own, or stop and tell you why.

## Make it yours.

*Your machines, your Git host, your rules — with an audit trail that includes the robots.*

- **[Self-host everything](SELF_HOSTING.md) →** Docker Compose or Helm, on your own infrastructure.
- **[Your Git host](https://multica.ai/docs/vcs-integration) →** GitHub, GitLab, Gitea, or Forgejo — self-hosted included.
- **[Workspaces](https://multica.ai/docs/workspaces) →** Separate agents, issues, and settings per team.
- **[Roles](https://multica.ai/docs/members-roles) and [access scopes](https://multica.ai/docs/agents#permissions-and-access) →** Give guests access to selected projects, manage workspace roles, and choose who can run each agent.
- **[Security model](https://multica.ai/docs/security-model) →** What an agent can reach, and what it can't.
- **[Slack, Feishu/Lark, DingTalk, WeCom, Telegram, and WeChat](https://multica.ai/docs/channels) →** Trigger and follow agent work where your team already talks. WeChat accepts private messages only from the account that scans its connection QR code. New Feishu/Lark connections are open to mainland-China Feishu only for now; DingTalk, WeCom, Telegram, and WeChat are [community-maintained](https://multica.ai/docs/community-maintained).
- **Web, [desktop](https://multica.ai/docs/desktop-app), and [mobile](https://multica.ai/docs/mobile-app) →** The same workspace on macOS, Windows, Linux, iPhone, and iPad — the iOS app builds from source today, not yet on the App Store.
- **[CLI and API](https://multica.ai/docs/cli) →** Every surface is scriptable. Agents drive Multica through the same CLI you do.

---

## Get started

- **Cloud** — sign up at **[multica.ai](https://multica.ai)**. No terminal required.
- **Desktop** — download **[Multica Desktop](https://multica.ai/download)** for macOS, Windows, or
  Linux. It connects the computer it runs on as a runtime automatically.
- **Self-host** — run the whole stack on your own infrastructure; see below.

| | Cloud | Desktop | Self-host |
| --- | --- | --- | --- |
| What it is | The hosted workspace at multica.ai, in your browser | An app for macOS, Windows, and Linux with a built-in daemon | The server, web app, and database on your own infrastructure |
| Where workspace data lives | Multica Cloud | On the server Desktop connects to: Cloud by default, or your [self-hosted instance](https://multica.ai/docs/desktop-app#connecting-to-a-self-hosted-instance) | Your servers |
| Where agents run | Computers you connect with the CLI | The computer Desktop runs on, plus any others you connect | Computers you connect to your server |
| Who runs the server | Multica | Whoever runs the server it connects to | You, including upgrades and backups |
| Choose it when | You want to start without hosting anything | You want agents on your own computer without a terminal | Workspace data must stay on your infrastructure |

Self-hosting for use inside your organization is free under the [license](#license).

The one prerequisite: the machine that will run agents needs at least one
[supported agent CLI](#supported-agent-clis-31) installed and signed in — Antigravity, Claude Code,
Codex, Cursor, and friends. Multica drives them; it doesn't ship them.

<details>
<summary><b>Self-hosting the whole thing</b></summary>

<br/>

```bash
curl -fsSL https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.sh | bash -s -- --with-server
multica setup self-host
```

On Windows, run both steps in PowerShell.

```powershell
$env:MULTICA_MODE="with-server"
irm https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.ps1 | iex
multica setup self-host
```

This pulls the official images from GHCR and requires Docker. See the
[Self-Hosting Guide](SELF_HOSTING.md); if the selected GHCR tag has not been published yet,
fall back to `make selfhost-build` from a checkout.

A self-hosted server sends one anonymous, deployment-level snapshot a day: the release version
plus bucketed counts, with no names, content, or IDs. Set `DO_NOT_TRACK=1` on the API server to
turn it off — [what's collected](SELF_HOSTING.md#anonymous-deployment-telemetry).

</details>

### Your first agent in five minutes

**1. Connect a computer.** A *runtime* is any machine agents can work on — your laptop, or a
cloud box. Desktop registers the computer it's running on automatically and detects the agent
CLIs installed there. On the web — or to add another machine — open **Team → Runtimes**, click
**Add runtime → Other machine or server**, and paste the two commands it shows into a terminal on
that machine.

**2. Create an agent.** Open **Team** in the sidebar and click **+** (**New agent**). Pick the runtime
you just connected, pick a provider, and give it a name — or let **Build with AI** generate the
configuration from a description. That name is how it shows up on the board and in comments.

**3. Assign it something.** File an issue and set the agent as assignee. It picks the task up,
runs it on your machine, comments as it goes, and moves the issue to review when it's done.

Full walkthrough: [Quickstart](https://multica.ai/docs/cloud-quickstart) · [Tutorial](https://multica.ai/docs/tutorial)

---

## Supported agent CLIs (31)

Multica does not ship a model. It drives the agent CLIs you already have installed and
authenticated — 31 of them — so switching providers is a dropdown, not a migration. The daemon
detects every supported CLI on a machine, and different agents in one workspace can use different CLIs.

| Provider | CLI | Provider | CLI |
| --- | --- | --- | --- |
| Claude Code | `claude` | OpenAI Codex | `codex` |
| Cursor Agent | `cursor-agent` | GitHub Copilot CLI | `copilot` |
| OpenCode | `opencode` | OpenClaw | `openclaw` |
| Hermes | `hermes` | Pi | `pi` |
| Antigravity | `agy` | CodeBuddy | `codebuddy` |
| DevEco Code | `deveco` | Grok | `grok` |
| Kimi | `kimi` | Kiro CLI | `kiro-cli` |
| Qoder CLI | `qodercli` | Qoder CN | `qoderclicn` |
| Qwen Code | `qwen` | QwenPaw | `qwenpaw` |
| Reasonix | `reasonix` | Trae CLI | `traecli` |
| DeepSeek Harness | `dsh` | Oh-My-Pi | `omp` |
| MiniMax Code | `mcode` | Dim | `dim` |
| Huawei Cloud CodeArts | `codearts` | ZeroClaw | `zeroclaw` |
| Muse Code | `muse` | Devin CLI | `devin` |
| Amp | `amp` | Factory Droid | `droid` |
| ZCode | `zcode` / ZCode Desktop | | |

Gemini CLI is not supported; it was removed from the built-in tools.

How they differ — models, MCP, session resume, steering, and skills — is in
[Supported AI coding tools](https://multica.ai/docs/providers). Installing and authenticating them:
[Install an agent runtime](https://multica.ai/docs/install-agent-runtime).

---

## Documentation

| I want to… | Start here |
| --- | --- |
| Get an agent doing something today | [Quickstart](https://multica.ai/docs/cloud-quickstart) · [Tutorial](https://multica.ai/docs/tutorial) |
| Understand how the pieces fit | [Core concepts](https://multica.ai/docs/concepts) · [How Multica works](https://multica.ai/docs/how-multica-works) |
| Share agents across a team | [Team agent pool](https://multica.ai/docs/team-agent-pool) · [Members and roles](https://multica.ai/docs/members-roles) · [Squads](https://multica.ai/docs/squads) |
| Create and configure agents | [Agents](https://multica.ai/docs/agents) · [Create an agent](https://multica.ai/docs/agents-create) · [Skills](https://multica.ai/docs/skills) |
| Get work to an agent | [Triggering agents](https://multica.ai/docs/triggering-agents) · [Assigning issues](https://multica.ai/docs/assigning-issues) · [Mentions](https://multica.ai/docs/mentioning-agents) |
| Connect my machines | [Daemon and runtimes](https://multica.ai/docs/daemon-runtimes) · [Install an agent runtime](https://multica.ai/docs/install-agent-runtime) |
| Connect Git and chat tools | [GitHub](https://multica.ai/docs/github-integration) · [Self-hosted Git](https://multica.ai/docs/vcs-integration) · [Channels](https://multica.ai/docs/channels) |
| Run it on my own infrastructure | [Self-hosting](SELF_HOSTING.md) · [Security model](https://multica.ai/docs/security-model) · [Environment variables](https://multica.ai/docs/environment-variables) |
| Script it | [CLI reference](https://multica.ai/docs/cli) · [CLI and daemon guide](CLI_AND_DAEMON.md) · [Auth tokens](https://multica.ai/docs/auth-tokens) |
| Drive Multica from Antigravity, Claude Code, Codex, or Cursor | [Multica MCP](https://multica.ai/docs/multica-mcp) · [Multica CLI skill](https://github.com/multica-ai/multica-cli) |
| Compare Multica with other tools | [Linear and Jira](https://multica.ai/docs/compare/linear-jira) · [OpenHands, Devin, Factory](https://multica.ai/docs/compare/openhands-devin-factory) · [Worktree managers](https://multica.ai/docs/compare/worktree-managers) |
| Work out why an agent is stuck | [Runs](https://multica.ai/docs/tasks) · [Troubleshooting](https://multica.ai/docs/troubleshooting) |

The docs are also available in [简体中文](https://multica.ai/docs/zh), [繁體中文](https://multica.ai/docs/zh-Hant),
[日本語](https://multica.ai/docs/ja), [한국어](https://multica.ai/docs/ko), [Français](https://multica.ai/docs/fr),
and [Português (Brasil)](https://multica.ai/docs/pt-BR).

---

## Architecture

```
   Web (browser)        Desktop (Electron)        iPhone · iPad (Expo)
         │                      │                          │
         ▼                      │                          │
  ┌──────────────┐              │                          │
  │   Next.js    │              │                          │
  │ pages + API  │              │                          │
  │    proxy     │              │                          │
  └──────┬───────┘              │  HTTPS + WebSocket       │
         ▼                      ▼                          ▼
  ┌───────────────────────────────────────────────────────────┐   ┌───────────────┐
  │                Go backend  (Chi + WebSocket)              │──>│ PostgreSQL 17 │
  └─────────────────────────────┬─────────────────────────────┘   └───────────────┘
                                │  runs over WebSocket
                        ┌───────┴────────┐
                        │  Agent daemon  │  runs on your machine, next to your code
                        └───────┬────────┘
                                │  spawns
            ┌───────────────────┴─────────────────────┐
            │  Antigravity · Claude Code · Codex · …  │
            └─────────────────────────────────────────┘
```

| Layer | Stack |
| --- | --- |
| Web | Next.js 16 (App Router) |
| Desktop | Electron, sharing the web UI packages |
| Mobile | Expo / React Native (iPhone and iPad) |
| Backend | Go (Chi router, sqlc, gorilla/websocket) |
| Database | PostgreSQL 17 (`pgcrypto` + `pg_trgm`) |
| Agent runtime | Local daemon executing any [supported agent CLI](#supported-agent-clis-31) |

---

## Development

Contributors: start with the [Contributing Guide](CONTRIBUTING.md).

**Prerequisites:** [Node.js](https://nodejs.org/) 22, [pnpm](https://pnpm.io/) 10.28.2, [Go](https://go.dev/) 1.26.9, [Docker](https://www.docker.com/)

```bash
make dev
```

`make dev` detects the main checkout or worktree, creates the env file and installs dependencies
as needed, prepares the database, runs migrations, and starts the API and web app.
For live co-editing in Docs, start with [`make up`](CONTRIBUTING.md#environments), which also
runs the collaboration service.

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full workflow, worktree support, testing, and
troubleshooting. The iOS client lives in [`apps/mobile/`](apps/mobile/) — its
[README](apps/mobile/README.md) covers building it onto your own device.

We release most weekdays, so `main` moves quickly — pull often.

---

## Why "Multica"?

**Mult**iplexed **I**nformation and **C**omputing **A**gent — a nod to Multics, the 1960s
operating system that introduced time-sharing so several people could use one machine as if each
had it to themselves.

Software teams have been single-threaded ever since: one engineer, one task, one context switch
at a time. We think agents make time-sharing relevant again, except the users multiplexing the
system are now both humans and machines. A small team shouldn't feel small.

The longer argument, and where we think this goes: **[VISION.md](VISION.md)**.

---

## License

[Multica License](LICENSE) — the complete Apache License 2.0 text plus additional conditions
covering hosted services, commercial embedding, and branding. Self-host it, modify it, build on
it; the exact terms are in the [LICENSE](LICENSE), attribution notices in [NOTICE](NOTICE).
