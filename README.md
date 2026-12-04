# OOD API

## Overview

ood-api gives programs the same view of an Open OnDemand site that a user has
in the Dashboard: their jobs and why they failed, their files, interactive
sessions, software modules, storage quotas and allocation balances, and
Project Manager projects. It installs as an Open OnDemand system app and runs
every request as the signed-in user, in that user's own per-user server. Most
sites will use it through [ood-agent](https://github.com/Sweet-and-Fizzy/ood-agent),
the in-portal assistant, which gets all of its portal tools from ood-api. The
same tools are also served as a REST API for scripts and as an MCP endpoint for
AI clients outside the portal.

**What people do with it:**

| | |
|---|---|
| **A researcher using the site's assistant in the Dashboard** | "How are my jobs doing?" The assistant lists recent jobs, says which failed and why, and points out jobs that asked for far more memory or time than they used. Where the site allows job submission, it proposes a corrected resubmission that runs only after the user confirms it. |
| **A researcher with Claude Desktop or another MCP client** | The same conversation from their own machine, connected to the portal's MCP endpoint with a token from the site's identity provider. |
| **A lab's analysis pipeline** | A Python script authenticates with a JWT, submits a chain of dependent jobs (each starting only after the previous one succeeds), and polls for completion, with no SSH keys to distribute or rotate. |
| **A CI runner** | A push to a repository triggers a benchmark job on the cluster, which reports its result back, using a revocable token rather than a shared account. |
| **A group's dashboard** | A web app shows queue depth, allocation balances and running jobs for a research group. Each viewer sees only what their own account can access, since the dashboard queries the API with their identity. |
| **A site operator** | Drops a markdown file in `agents.d/` stating local policy, such as which partitions to use and which accounts to charge, and assistants are told to read it before acting. |

ood-api has no end-user pages of its own. An optional Dashboard plugin adds a
page at `/pun/sys/dashboard/settings/api_tokens` where users manage
application tokens for clients outside the portal.

![The API Tokens page in the Dashboard, listing two tokens with their creation and expiry dates and a form to create another](docs/images/api-tokens-page.png)

This README is for administrators evaluating the app. The guides:

| | |
|---|---|
| [Installation](docs/installation.md) | Install, choose what to enable, configure authentication for outside clients, verify, troubleshoot |
| [User Guide](docs/user-guide.md) | For your users: authenticate, call the API, use the tools |
| [REST API](docs/api.md) | Every route, its parameters, errors and examples, and application tokens |
| [Job efficiency findings](docs/efficiency.md) | What the findings on finished jobs say, and the settings that tune them |
| [MCP Authentication](docs/mcp-auth.md) | Point an MCP client at your site, with or without OAuth discovery |
| [SECURITY.md](SECURITY.md) | The threat model, the controls and how to check them, and what is not defended |
| [Development](docs/development.md) | Local dev container |
| [Contributing](CONTRIBUTING.md) | Conventions, testing, how to submit a change |

## Before you evaluate

Three things worth knowing before you read further.

**Maturity.** v0.6.2. Verified against OOD 4.2.5 with Slurm, and running at a
small number of sites — see [Testing](#testing) for the current list. Treat it
as early software.

**Scheduler support is uneven.** Jobs and files work through
[`ood_core`](https://github.com/OSC/ood_core), OOD's scheduler adapter layer,
on any adapter (Slurm, PBS, LSF, Torque, SGE). Account discovery, queue
listing, cluster load, job history and efficiency findings need Slurm:

| Capability | Slurm | PBS Pro / LSF / Torque / SGE |
|---|---|---|
| Jobs: submit, list, get, cancel, hold, release | Yes | Yes |
| Files, environment, site context | Yes | Yes |
| Interactive sessions and apps, software modules, quotas and balances, projects | Yes | Yes |
| Accounts, queues, cluster load, job history | Yes | Mostly unsupported, returns `501` |
| Efficiency findings and `check_my_jobs` | Yes | No; other clusters are listed as skipped |

See [Compatibility & Maintenance](#compatibility--maintenance) for the
per-adapter detail.

**What this app can do as the user.** It runs as the signed-in user, so it can
do what that user can do. Most of its tools only read. Three operations destroy
or overwrite data and cannot be undone through the app: cancelling a job,
writing a file, and deleting a file or directory, recursively if asked.
Submitting a job runs a script as the user, so it can do anything the user can,
and it consumes allocation. **A fresh install is read-only.** Job submission and
file writes are off until you turn them on, and any single tool can be removed;
see [what to enable](docs/installation.md#what-to-enable). Every tool declares
whether it only reads or can destroy data, so an assistant can ask the user
before changing anything, and ood-agent proposes every change on a card the
user must confirm. ood-api itself never asks. [Security posture](#security-posture)
covers the limits placed on all of this, and what has no limit, such as
request rate.

## What it exposes

Every tool is available both as an MCP tool and as a REST route, under one
name. A site's settings refer to tools by that name, so turning a tool off
removes it from both.

- **Clusters.** The clusters the user can reach, each one's details, the
  accounts they can charge, queues and partitions, and current node, CPU and
  GPU load.
- **Jobs.** List, get, history, submit (optionally with dependencies), cancel,
  hold and release. `get_job` gives the scheduler's state and reason, when a
  waiting job is expected to start, and the last lines of a failed job's
  output. Cancel, hold and release act only on the user's own jobs, and history
  goes back at most 90 days.
- **Job efficiency.** On Slurm, `get_job` and `list_historic_jobs` say what a
  finished job used against what it asked for and what to change next time,
  and `check_my_jobs` (`GET /api/v1/jobs/check`) looks over the user's recent
  jobs and reports the few things most worth changing: failed jobs,
  including memory and time failures, and cores, memory, GPUs or time asked for but left unused. This is
  what answers "How are my jobs doing?". See
  [job efficiency findings](docs/efficiency.md).
- **Files.** List, read, find by name, write, append, make directories and
  delete, confined to the site's allowed roots.
- **Interactive sessions and apps.** The user's sessions with their status and
  the Dashboard page to connect, and the interactive apps the site offers with
  what each form asks for. Nothing is started or stopped.
- **Software.** Environment modules as the Dashboard's Module Browser lists
  them, with versions per cluster and any module to load first.
- **Quotas and allocations.** Storage quotas and allocation balances, from the
  files the Dashboard reads for its quota and balance warnings.
- **Projects.** The user's Project Manager projects, their launchers and the
  jobs logged for them, and the Dashboard page that opens a launcher. Nothing
  is submitted.
- **Environment.** Allowlisted environment variables, such as scheduler and
  module settings.
- **Site context.** Operator-authored markdown from `agents.d/`, so an
  assistant can read local policy before acting. Served as the `ood://context`
  MCP resource and at `GET /api/v1/context`.

Full detail: **[REST reference](docs/api.md)** for routes, request bodies and
error codes; **[User Guide](docs/user-guide.md#32-available-tools)** for each
tool, its parameters and its REST route. Job submission takes different
parameter shapes on the two surfaces: REST nests under `script` and
`options`, MCP is flat.

Every call writes a `key=value` audit line to the PUN log with the calling
user, the parameters and the outcome.

### Site context

`ood://context` serves whatever markdown you place in
`/etc/ood/config/agents.d/` to MCP clients as a *resource*: read-only context
a client fetches, as opposed to a *tool* it calls to act. It is **advisory**: a
well-behaved client reads it before acting, but nothing enforces it. Use it to
state site policy ("submit test jobs to the `debug` partition"), not as a
security control. Every user's assistant reads these files, so the directory
and each file must be owned by root and writable by neither the group nor
everyone; anything else is replaced with a note saying it was omitted, and
logged. [Writing site context](docs/site-context.md) says what to put in these
files, with templates and an example.

## How it works

ood-api adds no new trust boundary. It sits inside the machinery OOD already
uses to run apps as the signed-in user, and is reached in one of two ways.

```
  In the portal                          Outside the portal
  the user's browser                     curl · scripts · CI · Claude Desktop · Cursor
             │                                       │
             │  session cookie                       │  Authorization: Bearer <jwt>
             ▼                                       ▼
  ┌───────────────────────────────────────────────────────────────────────────┐
  │  Apache                                                                   │
  │  the portal's usual login                mod_auth_openidc validates the   │
  │                                          JWT against your IdP             │
  └──────────┬───────────────────────────────────────┬────────────────────────┘
             │  REMOTE_USER = alice                  │  REMOTE_USER = alice
             ▼                                       ▼
  ┌───────────────────────────────────────────────────────────────────────────┐
  │  alice's PUN, OOD's per-user server, running as alice                     │
  │                                                                           │
  │  ood-agent ─ starts ─▶ bin/mcp-stdio         /api/v1/*  and  /mcp         │
  │                             │                        │                    │
  │                             └───────────┬────────────┘                    │
  │                                         ▼                                 │
  │                ood-api: the same tools, settings and audit log            │
  └─────────────────────────────────────────┬─────────────────────────────────┘
                                            │  ood_core, and the files the Dashboard reads
                                            ▼
                    Slurm · PBS · LSF · Torque · SGE, and the user's files
```

On the left, the user talks to ood-agent in the Dashboard. ood-agent runs in
the user's PUN and starts ood-api's `bin/mcp-stdio` helper as the user for
each answer. The tools reach the network only through ood-agent's chat page,
so ood-agent's own authentication and cross-site protections are the boundary
there; turn `local` on only for programs you trust with that. On the
right, a client outside the portal sends a bearer token from your identity
provider, Apache validates it, and the request reaches ood-api's REST or MCP
endpoint in the same PUN. Either way, a call can only do what that user could
already do from a shell. See [Security posture](#security-posture) for the
limits placed on top of that.

## Requirements

- **Open OnDemand 4.x**, tested on 4.2.5, or 3.x where the PUN runs Ruby 3.1 or
  newer. Ruby 3.0 is no longer supported; use the 0.4 releases there. The
  project tools and the optional Dashboard plugin need 4.0 or later.
- Nothing on your compute nodes. The app runs on the OOD host and reaches
  clusters through `ood_core`.

**For the in-portal assistant, that is all.** ood-agent reaches ood-api
through `bin/mcp-stdio` on the portal host, so with `local: true`,
`mcp: false` and `rest: false`, ood-api needs no identity provider changes, no
Apache configuration and no NGINX staging.

**For clients outside the portal** (REST scripts, CI, MCP clients such as
Claude Desktop), you also need:

- **An OIDC identity provider that issues JWT access tokens**, with a JWKS
  endpoint Apache can reach. CILogon issues opaque access tokens unless it has
  configured a token handler for your client, which needs
  [a different setup](docs/mcp-auth.md#if-your-idp-issues-opaque-access-tokens).
  `mod_auth_openidc` already ships with OOD.
- Apache configured to accept bearer tokens, and the app registered once with
  NGINX. Both are in the
  [installation guide](docs/installation.md#2-configure-authentication).

## Installation

The full walkthrough is in **[docs/installation.md](docs/installation.md)**.

For the assistant only, clone a release into `/var/www/ood/apps/sys/ood-api`,
run `bundle install`, and write the settings the
[assistant-only section](docs/installation.md#installing-for-the-assistant-only)
lists. [ood-agent's installation guide](https://github.com/Sweet-and-Fizzy/ood-agent/blob/main/docs/installation.md)
covers the rest.

For clients outside the portal, also add bearer-token authentication in
Apache, register the app with NGINX, and verify. How long that takes depends
almost entirely on your identity provider. If it already issues JWT access
tokens and you know which claim maps to your usernames, it is a short job.

## Security posture

The app runs in the user's PUN as that user, so it grants no new privilege:
everything it can do, the user could already do from a shell. What changes is
*who can drive it*. An assistant that reads a file or a job's output can be
talked into acting on instructions that did not come from the user.

**Constraints.** File access is confined to the site's Dashboard file
allowlist if it has one, and otherwise to `$HOME`, `/tmp` and `Dir.tmpdir`,
with a deny-list refusing shell init files, `~/.ssh`, `~/.local/bin`,
credential stores, the token store and other paths an agent could use to leave
itself a way back in, enforced through symlinks, hardlinks and case variants
alike. Environment variables are allowlisted with credential-shaped names
refused. Scheduler job paths are validated like any other write, a job runs
in the user's home unless given another working directory, and job names,
queues, accounts and job ids must have the forms the scheduler uses. Every
operation is audit-logged.

The deny-list is not about stopping the user: they can still edit any of those
files from a shell. It is about ensuring an agent acting on injected input
cannot establish access that outlives the session.

**[SECURITY.md](SECURITY.md) is the full picture**: the threat model each
control follows from, how to verify the controls hold, what is deliberately not
defended, and which protections come from your deployment rather than from this
app. Read it before you deploy.

**What is not constrained:**

- **No rate limiting.** A looping client can hammer your scheduler through
  `squeue` and `sacct`, and nothing in the app throttles it. For clients
  outside the portal, Apache fronts every request, so a request-rate module
  there covers the whole portal: `mod_qos` or `mod_evasive`, or a reverse
  proxy such as nginx with `limit_req`. The bundled `mod_ratelimit` throttles
  bandwidth rather than request rate and will not help. Scheduler-side limits
  such as `MaxJobCount` or per-association QOS limits bound the damage rather
  than the rate, and are worth having anyway. We have not tested any of these
  configurations, so verify whichever you choose on your own site.
- **Read-only unless you say otherwise.** Job submission and file writes are
  opt-in, per site, and individual tools can be removed by name. A tool that
  is off is absent from the MCP tool list and its REST route returns 403. See
  [what to enable](docs/installation.md#what-to-enable).
- **No per-user or per-group enablement.** As an OOD `sys` app it is available
  to everyone who can log into the portal. Restricting it means not installing
  it, or removing it from `/var/www/ood/apps/sys`.
- **Recursive delete is a documented, valid call.** `delete_file` with
  `recursive` removes a directory tree. The deny-list protects the paths listed
  above and nothing else.
- **`options.native` is off unless you enable it.** It is raw argv for the
  submit command, so a caller can select any flag the scheduler accepts,
  including ones that override the paths this API validates. Set
  `OOD_API_ALLOW_NATIVE=true` if your site needs it, and note that job paths
  are then only as constrained as your scheduler makes them.
- **App tokens expire.** The user picks a lifetime when creating one (90 days
  by default, up to a site maximum of 365), and can revoke it sooner in the
  Dashboard. A site can allow tokens that never expire.
- **Revoking a JWT at your IdP has no effect until it expires.** Apache
  validates the signature and expiry statelessly. Short token lifetimes are the
  only mitigation available today.

## Testing

We're actively looking for sites to test ood-api on different schedulers and
OOD versions. If you try it, please let us know how it goes. Even a quick "it
worked on PBS" is helpful.

| Site | OOD Version | Scheduler | Status |
|------|-------------|-----------|--------|
| University of Kentucky | 3.x | Slurm | Tested |
| Wake Forest University | 4.1 | Slurm | In progress |
| Demo portal (Rocky Linux 9) | 4.2.5 | Slurm | Tested: REST and MCP with Dex and Keycloak JWTs, and ood-agent through `bin/mcp-stdio` |

To verify a deployment, see
[step 5 of the installation guide](docs/installation.md#5-verify). To work on
the code, see [Contributing](CONTRIBUTING.md) and
[docs/development.md](docs/development.md).

## Troubleshooting

For clients outside the portal, start with `/health`. It reports whether REST
and MCP are being served, which tools are on, which settings file was read and
whether it was found, and, when something is wrong with the settings, what.
For the assistant, the helper writes the settings it is serving to the user's
PUN log as an `op=capabilities` line each time it starts.

| What you see | Usual cause | What to do |
|---|---|---|
| An HTML page titled "App has not been initialized", with a 404 | The app was never staged with NGINX | Run the `nginx_stage app` command from [installation step 3](docs/installation.md#3-register-the-app-with-nginx) |
| 401 with a bearer token | Apache refused it: the token is expired, or was issued to a client the audience rule does not list | Check `exp` and the `aud` or `azp` claim against [step 2](docs/installation.md#2-configure-authentication) |
| 401 although Apache accepted the request | Application tokens are required and the `X-OOD-API-Token` header is missing, wrong or expired | Send the header; an expired token leaves `status=expired` in the PUN log |
| 403 "`write_file` is not enabled at this site" (or another tool) | A fresh install is read-only | Turn the group on in `config.yml`; see [what to enable](docs/installation.md#what-to-enable) |
| The assistant offers no ood-api tools | `local: true` is missing from `config.yml`, or the settings could not be understood | Read the helper's `op=capabilities` line in the user's PUN log: it shows `local=` and lists any problems. `/health` describes the web app, not the helper |
| 503 `misconfigured` | The settings could not be understood, so the app switched itself off | `/health` and the PUN log list the reasons; fix them and it comes back within seconds |
| 404 "not enabled at this site" | `rest` or `mcp` is switched off in the settings | Switch it back on in `config.yml` |
| Settings seem to have no effect | They are in a file the app does not read | `/health` names the file under `settings`; the directory takes the name the app is installed under |

The [installation guide](docs/installation.md#troubleshooting) covers these in
more detail, along with PUN and proxy problems.

## Known Limitations

- Application tokens never stand alone: a request must also satisfy Apache, with either a JWT or a session cookie. They are revocable per client, not an independent second factor
- PUN cleanup cron runs every 2 hours by default, so long-running API workflows may need this adjusted
- The Dashboard plugin and the project tools require OOD 4.0+
- MCP transport runs in stateless mode, so server-initiated notifications are not supported (a client sees a change to the site's enabled tools the next time it lists them)
- Hold, release and job dependencies are scheduler-dependent; not all schedulers support all of them
- Account discovery, queue listing, cluster load, job history and efficiency findings need Slurm; see the scheduler table under [Before you evaluate](#before-you-evaluate). Contributions to expand adapter coverage in `ood_core` would benefit all ood-api sites
- No rate limiting; see [Security posture](#security-posture)
- Historic job listings are **filtered to the authenticated user** (`job_owner` must match) and go back at most 90 days; the raw accounting API may return broader data on some schedulers
- Audit log output goes to stderr (the PUN's error.log), with no dedicated log file or rotation beyond OS logrotate

## Compatibility & Maintenance

ood-api uses [`ood_core`](https://github.com/OSC/ood_core) (`~> 0.31`) for
scheduler operations, through the adapter methods below. ood-api calls Slurm
through the adapter's command runner for a few accounting and partition fields
ood_core doesn't expose yet, such as a finished job's exit code, working
directory and unscaled memory, and a partition's memory limits. The site's
bin, conf, cluster and submit host settings apply as they do for the
Dashboard.

| Adapter method | Used by | Supported adapters (ood_core 0.31) |
|---|---|---|
| `submit`, `delete`, `info`, `info_where_owner` | Jobs | All |
| `hold`, `release` | Hold/release | Most (Slurm, PBS, LSF, Torque, SGE, etc.) |
| `accounts` | Account discovery | Slurm, HTCondor, PSI/J |
| `queues` | Queue discovery | Slurm |
| `cluster_info` | Cluster load | Slurm, PBS Pro, HTCondor, PSI/J |
| `info_historic` | Job history | Slurm |

Operations an adapter cannot perform return **501 `not_implemented`**
uniformly. `ood_core`'s base adapter returns an empty list for `accounts` and
`queues` where it raises for the others, so the API detects that case and
reports it as 501 too. An empty list therefore means you genuinely have none,
never "your scheduler cannot answer".

ood-api also reads some of the Dashboard's own files: interactive session
records, apps' `form.yml` and the Project Manager's project files. These are
not a published interface and can change between Open OnDemand releases, so
ood-api is tested against specific releases, currently 4.2.5.

When `ood_core` or Open OnDemand releases a new version, we review the
changelog, run the test suite against it, and update this section.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, conventions, and what CI
expects. The most useful contribution right now is **testing on a non-Slurm
scheduler** (PBS Pro, LSF, Torque, or SGE) and
[telling us what happened](https://github.com/Sweet-and-Fizzy/ood-api/issues).

This app is part of the [OOD Appverse](https://openondemand.connectci.org/affinity-groups/ood-appverse). Join the Appverse Affinity Group to connect with other contributors.

## License

[MIT License](LICENSE)

## Acknowledgments

Testing supported by Wake Forest University and the University of Kentucky. The agent context pattern (`/etc/ood/config/agents.d/`) was inspired by Purdue RCAC's [`rcac-mcp`](https://github.com/PurdueRCAC/rcac-mcp). The [CaRCC People Network](https://carcc.org/people-network/) discussion on sandboxing AI agents in HPC environments motivated much of the design.
