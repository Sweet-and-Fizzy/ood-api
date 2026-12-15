<!-- Site maintainers: this guide is based on ood-api's docs/user-guide.md template (v0.8.0). Note any local customizations here so future template updates don't overwrite them. -->

# OOD API — User Guide

A guide for **end users** of an Open OnDemand site that has deployed the OOD
API. It covers how to authenticate, call the REST API, and drive the MCP tools
from an LLM client.

This guide covers, in order: connecting an AI assistant (the fast path),
authenticating and calling the REST API directly, and the full MCP tool
reference with an example session. Skip to whichever one matches what you're
doing.

This guide is written generically. Wherever you see a placeholder like
`<your-ood-host>` or `<your-idp>`, substitute the value for your site.

> **Admins — before you publish this guide for your users:**
>
> - Replace `<your-ood-host>` and `<your-idp>` throughout with your site's
>   values.
> - If your site doesn't enable application tokens, you can delete §1.2 and
>   the related row in the "Which method do I use?" table below — it won't
>   apply to your users.
> - Add a support contact where users can go if they get stuck: `<your
>   support contact, e.g. hpc-help@example.edu or your ticketing system>`.
> - See the [Installation guide](installation.md) and
>   [MCP authentication](mcp-auth.md) for configuring the auth methods
>   described below.

---

## Connect an AI assistant

If you want to manage your HPC work by chatting with an AI assistant (Claude
Desktop, Claude Code, Cursor, etc.) instead of using a terminal, this is all
you need.

**1. Get these from your site administrator:** your OOD host address
(something like `ondemand.example.edu`), whether your site has "OAuth
discovery" set up, and, if your site gives you one, a client ID and callback
port for MCP clients. Your admin will know; they change the command below.

**2. Connect your client.** If your site has OAuth discovery, point your
client at the address and it'll open a browser for you to log in:

```bash
claude mcp add ood-hpc --transport http https://<your-ood-host>/pun/sys/ood-api/mcp
```

If your site gave you a client ID and callback port, add them:

```bash
claude mcp add ood-hpc --transport http \
  --client-id <client-id> --callback-port <port> \
  https://<your-ood-host>/pun/sys/ood-api/mcp
```

The login page is your site's usual one. Sign in only when your own client
opened it, and never enter a code someone else sent you: whoever started that
sign-in would get access to your account.

If your site has no OAuth discovery, you'll need a JWT from your identity provider first. Ask your
administrator for your site's issuer URL and client ID, then use a tool like
`oidc-agent` to get a token (see
[§1.1](#11-bearer-jwt-from-your-identity-provider) below for the full
walkthrough). Once you have it:

```bash
claude mcp add ood-hpc --transport http \
  --header "Authorization: Bearer <your-jwt>" \
  https://<your-ood-host>/pun/sys/ood-api/mcp
```

**3. Start chatting.** Once connected, just ask in plain language:

> "What clusters can I use?"
>
> "Submit my run.sh script to cluster1 in the batch queue."
>
> "Is my job running yet?"

That's it, the assistant handles the rest. Writing a script instead, or want
the full detail on authentication? Keep reading below. [Section 3](#3-using-the-mcp-tools)
covers the same ground in more depth if you want to see all the available
tools or what's happening under the hood, it's not required reading if the
steps above already worked for you.

---

## 1. Authenticating

Every request to the API runs as *you* — the OOD per-user process (PUN) executes
the app as your account. Before you can call anything, your request has to carry
proof of who you are. How you provide that depends on which method your site
enabled. There are two, and **your site may support one or both** — if you are
not sure which applies, ask your administrator.

### Which method do I use?

Already connected an AI assistant using the quick start above? You're done,
this section and the rest of the guide are for scripting and the full
authentication reference.

Most sites authenticate with an OpenID Connect identity provider and use
**bearer JWTs** (§1.1) — that is the normal path for calling the API and for
connecting MCP clients. Some sites additionally enable **application tokens**
(§1.2), either because their provider can't issue a verifiable JWT or because
they want a separate revocable credential per client. You'll know your site
uses them if your OOD Dashboard has an API Tokens page.

| You want to… | Use |
|---|---|
| Call the API or connect an MCP client (Claude Code, Claude Desktop, Cursor, …) | **Bearer JWT** (§1.1) — the usual method |
| Run unattended automation or CI | **Bearer JWT** (§1.1) |
| Use a site whose Dashboard has an API Tokens page | Whatever gets you past your site's login, **plus** an application token (§1.2) |
| Use a site that has no verifiable-JWT provider (e.g. Google OIDC) | Session cookie **plus** an application token (§1.2) |

An application token never travels alone — it accompanies whatever your site's
Apache accepts. If that is a JWT, the pairing is easy. If your site has no
verifiable-JWT provider, it is a **browser session cookie**, which you have to
copy out of DevTools and which expires with your OIDC session (8 hours by
default). That is tolerable for occasional interactive use and awkward for
anything unattended — see §1.2 before building a pipeline on it.

Quick test that you can reach the API at all:

```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://<your-ood-host>/pun/sys/ood-api/health
# -> {"status":"ok","rest":true,"mcp":true,"local":false,"tools":[...],...}
```

`/health` skips the application-token check, but Apache still guards it like
every other path — without a valid session or JWT you get a redirect to your
identity provider, not a reply.

### 1.1 Bearer JWT (from your identity provider)

This is the usual method. The API does **not** issue or validate JWTs. A JWT
comes from the OpenID Connect identity provider (IdP) that your OOD site
authenticates against, and Apache validates it before the request reaches this
app — so a 401 on a bearer token is an Apache or IdP problem, not an API one.

Getting a token from an OIDC provider by hand is fiddly and provider-specific, so
rather than crafting OAuth requests yourself, use a maintained CLI token tool:

- **[oidc-agent](https://indigo-dc.github.io/oidc-agent/)** — the common choice in
  research computing. It manages OIDC tokens like `ssh-agent` manages keys, works
  with arbitrary providers, and signs you in through your browser. Avoid its
  device flow unless your site recommends it: a device code can be phished, and
  never enter one that someone else sent you. Packaged for apt and Homebrew.
- **[oauth2c](https://github.com/cloudentity/oauth2c)** or
  **[oidc-cli](https://github.com/jentz/oidc-cli)** — lighter alternatives that
  fetch a token via any grant type.

You configure the tool once with values your site provides — the **issuer URL**
and a **client ID** (and secret, if your site's client needs one). **Ask your
administrator for these**, and whether they've registered a client for the API;
some sites publish a ready-made helper or a wrapper script. The tool then prints a
token you pass as a bearer header:

```bash
curl -H "Authorization: Bearer <your-jwt>" \
     https://<your-ood-host>/pun/sys/ood-api/api/v1/clusters
```

JWTs expire (after minutes to a day, depending on your site's identity
provider), so a long-running script will start
getting `401` responses and must fetch a fresh token; `oidc-agent` will refresh
one for you on demand. MCP clients using OAuth discovery (§3.1) handle this
refresh automatically.

If your site's IdP can't issue a verifiable JWT (e.g. Google OIDC), the JWT path
isn't available — use application tokens (§1.2) instead.

> MCP clients using OAuth discovery can skip all of this — the client performs the
> login flow for you in a browser. See §3.1 and
> [MCP authentication](mcp-auth.md).

### 1.2 Application tokens (if your site enabled them)

Some sites enable application tokens as well — either because their IdP
can't issue a verifiable JWT, or so you can hold a separate revocable credential
per client. You'll know this applies if your OOD Dashboard has a
API Tokens page at `/pun/sys/dashboard/settings/api_tokens`. If it does, you can
issue a token yourself:

1. Open the OOD Dashboard in your browser and log in as usual.
2. Go to `/pun/sys/dashboard/settings/api_tokens`.
3. Enter a descriptive name (e.g. "my laptop", "analysis script").
4. Click **Generate Token** and **copy it immediately** — it is shown only once.

An application token identifies you to the API, but it does **not** replace your
OOD login. With OOD's default Apache auth, a request carrying only a bearer token
is redirected to the login page — so from a terminal you send **both** your OOD
session cookie and the token.

This next part looks more technical than it is: your browser is already
holding that session cookie from when you logged in, you just need to copy it
out once. In Chrome or Firefox, open DevTools (F12), go to the
Application (Chrome) or Storage (Firefox) tab, find Cookies for your OOD site,
and copy the value of `mod_auth_openidc_session`. Then:

```bash
curl -H "Cookie: mod_auth_openidc_session=<your-session-cookie>" \
     -H "X-OOD-API-Token: <your-app-token>" \
     https://<your-ood-host>/pun/sys/ood-api/api/v1/clusters
```

The token expires after the lifetime you chose when you created it (90 days
unless you picked another), and the token page shows the date. Create a new
one before then. If you're pairing it with a browser session cookie, that
cookie lasts only as long as your OIDC session — log in again to refresh it.

An app token always accompanies something Apache accepts; it never replaces it.
MCP clients can use one if they can set two headers (`Authorization: Bearer
<your-jwt>` plus `X-OOD-API-Token`). For unattended work, a JWT alone (§1.1) is
simpler.

---

## 2. Using the REST API

Base URL: `https://<your-ood-host>/pun/sys/ood-api/api/v1`

Every endpoint returns JSON. A minimal example — list the clusters you can reach:

```bash
curl -H "Authorization: Bearer <your-jwt>" \
     https://<your-ood-host>/pun/sys/ood-api/api/v1/clusters
```

The full REST reference — every endpoint, request body, response shape, error
code, plus runnable Python and shell examples — is in
**[docs/api.md](api.md)**. Start there for anything beyond the basics.

---

## 3. Using the MCP tools

The API also exposes a Model Context Protocol (MCP) server, so an LLM client can
manage your HPC work conversationally. The client discovers the tools and their
parameters automatically once connected — you drive it with plain requests like
"list my running jobs on cluster1."

### 3.1 Connecting a client

MCP endpoint: `https://<your-ood-host>/pun/sys/ood-api/mcp`

The simplest connection (Claude Code, static token):

```bash
claude mcp add ood-hpc --transport http \
  --header "Authorization: Bearer <your-jwt>" \
  https://<your-ood-host>/pun/sys/ood-api/mcp
```

If your site set up OAuth discovery, you can omit the header and the client
handles login in a browser. Full client setup for Claude Code, Claude Desktop,
and Cursor — including auto-refreshing tokens — is in
**[MCP authentication](mcp-auth.md)**.

### 3.2 Available tools

Up to 32 tools, grouped by area, required parameters in **bold**. A site
chooses which to enable: by default only the ones that list and read, with job
submission and file writes turned on separately. Your client shows the ones
your site offers. Chatting
with an AI client? You don't need to memorize this, it fills in the tool and
parameters itself. This reference matters most for calling tools directly or
scripting against the REST API.

Every tool is also a REST route, listed in the last column, and a tool your
site has turned off is off on both. The parameters are the MCP tool's; REST
takes the same values as query parameters or a JSON body, sometimes under
other names, so check [the REST reference](api.md) for each route.

Four tools depend on your scheduler (`list_accounts`, `list_queues`,
`get_cluster_info`, `list_historic_jobs`): fully supported on Slurm, elsewhere
they often return "not supported by the … adapter", that's your scheduler,
not a broken install.

Each tool tells the client whether it only reads, whether it can destroy or
overwrite data, and whether repeating it is harmless. Clients that honor these
hints can skip confirmation for reads and ask before `cancel_job`,
`write_file`, or `delete_file`. Whether a client asks is up to the client, so
check yours before trusting it with write access.

**Clusters**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_clusters` | — | List clusters you can reach | `GET /api/v1/clusters` |
| `get_cluster` | **cluster_id** | Get cluster details | `GET /api/v1/clusters/:id` |
| `list_accounts` | **cluster_id** | List accounts you can charge jobs to | `GET /api/v1/accounts` |
| `list_queues` | **cluster_id** | List queues and partitions, with each Slurm partition's limits, and, where a partition limits who may submit, whether you can and with which of your accounts | `GET /api/v1/queues` |
| `get_cluster_info` | **cluster_id** | Get node, CPU, and GPU utilization | `GET /api/v1/cluster_info` |

**Jobs**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_jobs` | **cluster_id** | List your active jobs | `GET /api/v1/jobs` |
| `get_job` | **cluster_id**, **job_id**, optional `brief` | Get job details, including the scheduler's own state and reason, what a waiting job is waiting for and when it is expected to start, and on Slurm the reservation holding your waiting job back and the longest time limit that would let it run first, run time against the time limit, the working directory and script, and on Slurm the output and error files, with their last lines for a running, suspended or failed job | `GET /api/v1/jobs/:id` |
| `list_historic_jobs` | **cluster_id** | List completed jobs (accounting), from the last 90 days at most | `GET /api/v1/jobs/historic` |
| `check_my_jobs` | — | Report the few things most worth changing across your recent finished jobs on Slurm: failed jobs, including memory and time failures, and resources asked for but unused | `GET /api/v1/jobs/check` |
| `submit_job` | **cluster_id**, **script_content**, plus optional parameters (see below) | Submit a batch job | `POST /api/v1/jobs` |
| `check_submit_job` | the same as `submit_job` | Ask Slurm whether it would accept the job now, without submitting it: Slurm's start estimate, or the reason it would refuse the job. Slurm judges against the nodes available now, so a job it refuses may still be accepted and wait when submitted | `POST /api/v1/jobs/test` |
| `resubmit_job` | **cluster_id**, **job_id**, **changes**, **plan_id** (from `check_resubmit_job`) | Run one of your finished jobs again with only its time, memory, CPUs per task, tasks, nodes or GPUs changed, each, and the core-hours and GPU-hours, at most twice the original's, within the partition's limits, and at most three reruns a week of jobs alike. The script, working directory and other options are the ones it was submitted with: kept by ood-api for jobs submitted through it, or Slurm's own record for other jobs where the site keeps job scripts. A job submitted from a terminal reruns without that terminal's environment, and the preview says so. Output and error files without the job id in their names get it, so the earlier run's are kept | `POST /api/v1/jobs/:id/resubmit` |
| `check_resubmit_job` | **cluster_id**, **job_id**, **changes** | Show what `resubmit_job` would run, without running it: the script, working directory, changes, output files, and whether the script matches the copy Slurm kept | `POST /api/v1/jobs/:id/resubmit/check` |
| `cancel_job` | **cluster_id**, **job_id** | Cancel one of your jobs | `DELETE /api/v1/jobs/:id` |
| `hold_job` | **cluster_id**, **job_id** | Hold one of your queued jobs | `POST /api/v1/jobs/:id/hold` |
| `release_job` | **cluster_id**, **job_id** | Release one of your held jobs | `POST /api/v1/jobs/:id/release` |

`submit_job`'s optional parameters: `workdir`, `job_name`, `queue_name`,
`accounting_id`, `wall_time` (seconds), `output_path`, `error_path`,
and dependencies (`after`, `afterok`, `afternotok`, `afterany`). There is also
`native`, raw scheduler arguments, which most sites leave disabled — it is
refused unless your administrator has set `OOD_API_ALLOW_NATIVE=true`.

Without `workdir`, the job runs in your home directory. A `workdir`,
`output_path` or `error_path` under `/tmp` or another temporary directory is
refused, because the job runs on a compute node whose `/tmp` is not the one
you see. A job name may be up to 128 letters, digits and `_ . + @ : = -`,
and may not start with `-` or `=`. `queue_name` may name several partitions separated by
commas.

`resubmit_job` and `check_resubmit_job` take `changes` as an object holding
only what changes: `time` (seconds), `memory` (such as `16G`, in the form the
job asked for it: per node, per CPU or per GPU), `cpus_per_task`, `ntasks`,
`nodes` and `gpus`.

> MCP tools take **flat** parameters, as listed above — `script_content`,
> `job_name`, `wall_time`. The REST API nests the same values under `script`
> and `options` (`script.content`, `options.job_name`). If you are switching
> between the two, see [the REST reference](api.md#submit-job).

**Files** (paths must be absolute, or start with `~`, and be within your allowed roots. If your site
restricts the Open OnDemand file browser, the same directories apply here.
Otherwise the roots are your home directory, `/tmp`, and the directory
`$TMPDIR` points at, which on a compute node is often per-job scratch)

Some paths inside your home are off limits even though you own them. Anything
that could let an assistant change how you log in or run commands later:
`~/.ssh`, your shell startup files (`.bashrc`, `.zshrc`, `.profile`,
`.bash_aliases`, …), `~/.local/bin`, `~/.config/ondemand`, the assistant's
conversation store in `~/ondemand/data/sys/ood-agent`,
`~/.config/systemd/user`, `~/.config/autostart`, `~/.config/git`,
`.gitconfig`, `.netrc`, `.forward`, `.pam_environment`, cloud, cluster,
package and container credentials (`~/.aws`, `~/.kube`, `~/.docker`,
`~/.gnupg`, `.npmrc`, `.pypirc` and similar), the connection details and
passwords of your interactive sessions, and the inside of any `.git`
directory. Reads and writes both return "not accessible through this API".
Code that runs when a program starts can be read but not changed: your own
Python packages in `~/.local/lib`, IPython profiles and Jupyter kernel specs,
conda installs, editor, tmux and module system settings, VS Code task and
launch files, and your sandbox apps. The [API guide](api.md#files) has the full list. You can still edit them
normally in a shell or the Files app — the restriction only stops an assistant
from establishing access that outlasts the conversation.

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_files` | **path** | List a directory, with each file's size and when it last changed | `GET /api/v1/files` |
| `find_files` | **path**, **name**, optional `order` | Find files by name under a directory, such as every `*.out` file in a project, with each file's size and when it was last modified. The name is a pattern of at most 255 bytes, whose `{a,b}` groups expand to at most 64 patterns. `order` is `largest` or `newest`, for the biggest or most recently modified files the search reaches within its limits | `GET /api/v1/files/find` |
| `read_file` | **path**, optional `max_size` | Read a file | `GET /api/v1/files/content` |
| `file_info` | **path** | Describe a file without reading it out: whether it exists, its kind, size, mode and last change, and for a file whether it holds text and its SHA-256 | `GET /api/v1/files/info` |
| `write_file` | **path**, **content**, optional `append` | Write or append | `PUT /api/v1/files` |
| `create_directory` | **path** | Make a directory | `POST /api/v1/files?type=directory` |
| `delete_file` | **path**, optional `recursive` | Delete a file or directory | `DELETE /api/v1/files` |

**Environment**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_env` | optional `prefix` | List allowed environment variables | `GET /api/v1/env` |
| `get_env` | **name** | Get one variable | `GET /api/v1/env/:name` |

**Interactive apps**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_interactive_sessions` | — | Your interactive sessions (Jupyter, a desktop and so on), newest first, with their status and the Dashboard page to connect to them | `GET /api/v1/sessions` |
| `list_interactive_apps` | — | The interactive apps the site offers, each sub-app on its own, with what its form asks for and the Dashboard page that starts one | `GET /api/v1/interactive_apps` |

**Projects**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_projects` | — | Your projects in the Dashboard's Project Manager, with each one's directory and Dashboard page | `GET /api/v1/projects` |
| `get_project` | **project_id** | A project's launchers, with the ids of the fields each form asks for, and the jobs the Project Manager logged for it: the status it last saw and the status now. A launcher's defaults and choices are filled in by the Dashboard, so they are not shown | `GET /api/v1/projects/:id` |
| `open_launcher` | **project_id**, **launcher_id** | The Dashboard page for a launcher. It submits nothing: you check the form there and press Launch | `GET /api/v1/projects/:id/launchers/:launcher_id` |

**Software**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `list_software` | optional `name`, optional `cluster_id` | Software installed as environment modules, as the Module Browser shows it: versions per cluster and any module to load first. Needs the site's module list (`module_file_dir`) | `GET /api/v1/software` |

**Quotas and allocations**

| Tool | Parameters | Does | REST route |
|---|---|---|---|
| `get_quota_and_balance` | — | Your storage quotas and allocation balances, from the files the Dashboard reads for its warnings | `GET /api/v1/usage` |

There is also an `ood://context` resource carrying your site's policies and
guidance, at `GET /api/v1/context` over REST; a well-behaved client reads it
before acting.

### 3.3 Example session

Once connected, you drive the tools in natural language. A typical
submit-and-monitor session:

> **You:** What clusters can I use?
> *(client calls `list_clusters`)*
>
> **You:** On cluster1, what accounts and queues do I have?
> *(client calls `list_accounts` and `list_queues` with cluster_id "cluster1")*
>
> **You:** Submit a job to cluster1 in the "batch" queue on account PROJ1 that
> runs my `~/run.sh`, name it "analysis".
> *(client calls `submit_job` with cluster_id, queue_name, accounting_id,
> job_name, and script_content — reading your script if needed)*
>
> **You:** Is it running yet?
> *(client calls `list_jobs` or `get_job` to report status)*

The discover-first pattern — check accounts and queues before submitting — avoids
the most common submission errors, since valid values differ per site.

---

## Getting help

Something here not matching what you're seeing, or stuck partway through?
Contact `<your site's support contact, e.g. hpc-help@example.edu or your
ticketing system>`.

## See also

- **[docs/api.md](api.md)** — complete REST API reference with examples
- **[docs/mcp-auth.md](mcp-auth.md)** — MCP client auth setup (static token and
  OAuth discovery)
- **[README](../README.md)** — what the app does, and what it can reach
- **[Installation](installation.md)** — for your administrator
