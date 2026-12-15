# Open OnDemand REST API

The Open OnDemand REST API provides programmatic access to HPC resources through OOD's scheduler abstraction layer. This API is designed for AI agents, automation scripts, and external tools that need to manage jobs, files, and the runtime environment without using the web interface.

## Table of Contents

- [Overview](#overview)
- [Authentication](#authentication)
- [API Reference](#api-reference) — [Health](#health) · [Clusters](#clusters) · [Jobs](#jobs) ·
  [Historic Jobs](#historic-jobs) · [Check My Jobs](#check-my-jobs) · [Files](#files) ·
  [Environment Variables](#environment-variables) · [Accounts](#accounts) ·
  [Queues](#queues) · [Cluster Info](#cluster-info) ·
  [Interactive Sessions](#interactive-sessions) · [Software](#software) ·
  [Quotas and Balances](#quotas-and-balances) · [Projects](#projects) · [Context](#context)
- [Error Handling](#error-handling)
- [Examples](#examples)
- [Application tokens](#application-tokens)
- [Security Considerations](#security-considerations)

## Overview

JSON over HTTP, rooted at:

```
https://<your-ood-host>/pun/sys/ood-api/api/v1
```

Scheduler operations go through OOD's `ood_core` adapters, so behaviour follows
whatever your site runs. Some endpoints are Slurm-only — see
[Compatibility](../README.md#compatibility--maintenance).

The same operations are also exposed as MCP tools at `/mcp`, backed by the same
handlers. Tool names and parameters are listed in the
[User Guide](user-guide.md#32-available-tools); note the MCP tools take flat
parameters where REST nests them.

## Authentication

Apache authenticates the request before it reaches ood-api, and OOD's per-user
nginx (PUN) runs the app as that user. Send an **`Authorization: Bearer <jwt>`**
header with a JWT from your identity provider:

```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/clusters
```

That is all most clients need, and it is what every example below assumes. It
requires your site to have configured Apache for bearer validation — see the
[installation guide](installation.md#2-configure-authentication).

Sites may additionally require a per-client **application token** in an
`X-OOD-API-Token` header, alongside the JWT. If your OOD Dashboard has an
**API Tokens** page, yours is one of them — see
[Application tokens](#application-tokens) at the end of this document.

### Content-Type on writes

`POST`, `PUT`, and `PATCH` requests must send `Content-Type: application/json`,
or the API returns **415** — whether or not they carry a body. `DELETE` is
exempt. Every example below already does this.

This is a CSRF defense rather than a parsing requirement. With OOD's default
session-cookie authentication, a browser attaches your session to a
cross-origin form post automatically, so an attacker's page could otherwise
drive writes, deletes, and job submissions as you. An HTML form can only send
three content types, none of them JSON, and anything else triggers a preflight
that this API does not answer.

An `X-OOD-API-Token` header does not exempt a request. The filter cannot tell
a valid token from an invented one without running authentication, and where
application tokens are disabled there is no authentication to run — so
accepting the header's presence would let any value through.

`DELETE` is the one exemption, and it is scoped to the method rather than to
the body: no HTML form can issue a `DELETE`. Every other write needs
`Content-Type: application/json`, including a bodyless one such as
`POST ?touch=1`.


## API Reference

All endpoints return JSON responses with the following structure:

**Success Response:**
```json
{
  "data": { ... }
}
```

**Error Response:**
```json
{
  "error": "not_found",
  "message": "Cluster not found"
}
```

### Health

Confirms the app is running and serving requests. Used by the install and
upgrade checks, and suitable for a monitoring probe.

```
GET /health
```

**Response:**
```json
{
  "status": "ok",
  "rest": true,
  "mcp": "read_only",
  "local": true,
  "tools": ["get_cluster", "get_cluster_info", "..."],
  "tools_by_surface": {
    "local": ["get_cluster", "get_cluster_info", "submit_job", "..."],
    "mcp": ["get_cluster", "get_cluster_info", "..."],
    "rest": ["get_cluster", "get_cluster_info", "submit_job", "..."]
  },
  "app_tokens": false,
  "file_access": "pinned",
  "from_environment": [],
  "settings": "/etc/ood/config/apps/ood-api/config.yml (found)",
  "env": "/etc/ood/config/apps/ood-api/env (not found)",
  "problems": []
}
```

`status` is `ok` when REST, MCP or local programs are served, `disabled` when
the site has switched all of them off, and `misconfigured`, with HTTP 503, when the site's
settings could not be understood; `problems` then says why. `rest`, `mcp` and
`local` are each `true`, `false` or `"read_only"`, so a client checking whether
a surface is served should test for `false`, not for `true`. `tools` lists what
the site has enabled, and `tools_by_surface` what each surface serves, which is
nothing for one that is off. `settings` and `env` name the two files the app reads
its configuration from, and `from_environment` lists the settings held by
environment variables.

**Authentication.** This is the one endpoint outside the application-token
check — it is not under `/api/v1/`, which is what that filter guards. It is
**not** unauthenticated: Apache sits in front of the whole portal, so a request
with no valid session or JWT gets a **302** to your IdP rather than a 200. A
monitoring probe therefore needs a credential like any other client, and a
probe that follows redirects will report success on the IdP's login page —
check for `200` with `"status":"ok"` in the body, not merely a non-error.

**Errors:**
- 302 - No valid session or bearer token (redirect to the IdP, from Apache)

### Clusters

#### List Clusters

Returns the HPC clusters that allow job submission. A cluster the site marks `hidden` is left out and cannot be used by id either.

```
GET /api/v1/clusters
```

**Response:**
```json
{
  "data": [
    {
      "id": "cluster1",
      "title": "Cluster One",
      "adapter": "slurm",
      "login_host": "login1.example.edu"
    },
    {
      "id": "cluster2",
      "title": "Cluster Two",
      "adapter": "slurm",
      "login_host": "login2.example.edu"
    }
  ]
}
```

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/clusters
```

#### Get Cluster

Returns details for a specific cluster.

```
GET /api/v1/clusters/:id
```

**Parameters:**
- `id` (path) - Cluster identifier

**Response:**
```json
{
  "data": {
    "id": "cluster1",
    "title": "Cluster One",
    "adapter": "slurm",
    "login_host": "login1.example.edu"
  }
}
```

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/clusters/cluster1
```

### Jobs

#### List Jobs

Returns all jobs for the authenticated user on a specified cluster.

```
GET /api/v1/jobs?cluster=:cluster_id
```

**Parameters:**
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": [
    {
      "job_id": "12345",
      "cluster": "cluster1",
      "job_name": "my-simulation",
      "job_owner": "alice",
      "status": "running",
      "native_state": "running",
      "queue_name": "batch",
      "accounting_id": "PAS1234",
      "submitted_at": "2024-01-15T10:30:00Z",
      "started_at": "2024-01-15T10:35:00Z",
      "wallclock_time": 1800,
      "wallclock_limit": 3600
    }
  ]
}
```

**Job Status Values.** `status` is always one of these five, on every
scheduler, so a client can branch on it portably:

- `queued` - Job is waiting in queue
- `queued_held` - Job is held in queue
- `running` - Job is executing
- `suspended` - Job execution is suspended
- `completed` - Job has finished

Responses also carry **`native_state`**, your scheduler's own word for the
same job — `pending`, `cancelled`, `timeout`, `node_fail` and so on for Slurm.
It is `null` when the adapter exposes no native state.

Use `native_state` when you need an outcome `status` cannot express:
`cancelled`, `timeout`, and `failed` all arrive as `completed`, because
`ood_core` has no separate value for them. Treat it as scheduler-specific —
its values are not portable and are not enumerated here.

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs?cluster=cluster1"
```

**Errors:**
- 400 - Missing `cluster` parameter
- 404 - Cluster not found
- 501 - Not supported by this cluster's scheduler adapter
- 503 - Scheduler communication error

#### Get Job

Returns details for a specific job.

> **Finished jobs age out.** A job stays queryable here for as long as your
> scheduler retains it — Slurm's `MinJobAge`, 300 seconds by default. After
> that it is gone from the active queue and this endpoint returns **404**; use
> [List Historic Jobs](#list-historic-jobs) for completed work. A polling loop
> should therefore treat 404 as "finished and aged out", not as an error, and
> should stop rather than retrying. A scheduler this endpoint cannot reach is
> reported as **503**, never as 404, so the two cases are safe to tell apart.

```
GET /api/v1/jobs/:id?cluster=:cluster_id
```

**Parameters:**
- `id` (path) - Job identifier
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": {
    "job_id": "12345",
    "cluster": "cluster1",
    "job_name": "my-simulation",
    "job_owner": "alice",
    "status": "running",
    "native_state": "running",
    "queue_name": "batch",
    "accounting_id": "PAS1234",
    "submitted_at": "2024-01-15T10:30:00Z",
    "started_at": "2024-01-15T10:35:00Z",
    "wallclock_time": 1800,
    "wallclock_limit": 3600
  }
}
```

The response also has `details`, with what the scheduler says beyond the
fields above, such as its state and reason, the expected start of a waiting
job, and its working directory and files. On Slurm, your own waiting job
whose reason names a reservation other than its own, such as
`ReqNodeNotAvail, Reserved for maintenance`, has `details.reservations`, the
soonest first:

```json
"reservations": [
  {
    "name": "maint_dec8",
    "start_time": "2026-12-08T06:00:00-05:00",
    "end_time": "2026-12-08T18:00:00-05:00",
    "maintenance": true,
    "longest_time_limit": 324000
  }
]
```

`longest_time_limit`, given for the soonest reservation only, is the longest
time limit in seconds, in whole minutes, that would end before the reservation
begins for a job that starts within five minutes. It is left out when the
soonest reservation is already in place. Only maintenance reservations and
those that take in the job's account or user are listed. Where Slurm's
`PrivateData` hides reservations, none are.

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs/12345?cluster=cluster1"
```

**Errors:**
- 400 - Missing `cluster` parameter, or an `id` that is not a job id (it must
  start with a letter or digit and hold only letters, digits and `_.[]%+-`,
  with commas only inside `[]`,
  up to 128 characters)
- 404 - Cluster not found, or no such job (see note above)
- 501 - Not supported by this cluster's scheduler adapter
- 503 - Scheduler communication error

#### Submit Job

Submits a new job to the specified cluster. Unlike other job endpoints that use a query parameter, the cluster is specified in the JSON request body.

> The REST body **nests** the script and options (`script.content`,
> `options.job_name`, `options.wall_time`). The equivalent MCP tool takes the
> same values **flat** (`script_content`, `job_name`, `wall_time`) — see the
> [MCP tool reference](user-guide.md#32-available-tools). Sending the flat form to REST
> returns 400 `"script.content must be a string"`.

```
POST /api/v1/jobs
Content-Type: application/json
```

**Request Body:**
```json
{
  "cluster": "cluster1",
  "script": {
    "content": "#!/bin/bash\n#SBATCH --nodes=1\necho 'Hello World'",
    "workdir": "/users/alice/project"
  },
  "options": {
    "job_name": "my-job",
    "queue_name": "batch",
    "accounting_id": "PAS1234",
    "wall_time": 3600,
    "native": ["-N", "2"]
  }
}
```

**Request Fields:**

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `cluster` | string | Yes | Target cluster ID |
| `script.content` | string | Yes | Job script content |
| `script.workdir` | string | No | Working directory for the job (default: your home directory) |
| `options.job_name` | string | No | Name for the job: letters, digits and `._+@:=-`, up to 128 characters, not starting with `-` or `=` |
| `options.queue_name` | string | No | Queue/partition to submit to: letters, digits and `._+@:-`, up to 128 characters, not starting with `-`; a comma-separated list of partitions is accepted |
| `options.accounting_id` | string | No | Account/project to charge, with the same characters as `queue_name` |
| `options.wall_time` | integer | No | Wall time limit in seconds |
| `options.output_path` | string | No | Path for stdout. Of the scheduler's filename patterns, only `%j %J %A %a %s %t %n %b %I` and `%%` may be used |
| `options.error_path` | string | No | Path for stderr, with the same patterns as `output_path` |
| `options.native` | array | No | Passed to the scheduler as command-line arguments, verbatim — see the note below |
| `options.after` | array | No | Job IDs that must start before this job is eligible |
| `options.afterok` | array | No | Job IDs that must complete successfully |
| `options.afternotok` | array | No | Job IDs that must fail |
| `options.afterany` | array | No | Job IDs that must complete (any exit status) |

**`options.native` is disabled by default.** It is raw scheduler argv, and
a caller can use it to override the paths this API validates — so a site that
wants it must set `OOD_API_ALLOW_NATIVE=true`. Without that, a request
carrying `native` is refused with 400.

When enabled: it must be a flat array of strings or numbers — any other shape
is refused with 400. Each element becomes a separate
command-line argument to the submit command — `["-N", "2"]` becomes `sbatch -N 2`.
Each element may hold only letters, digits and `._-/%+=:@~,[]`, so a value
containing a space, `;`, `$(…)`, `&` or other punctuation is refused with 400. But any flag the
scheduler accepts is available through it, including ones that override the
other options in this request: a `native` of `["--partition=other"]` wins over
`options.queue_name`. It grants no privilege the user does not have — they could
run the submit command directly — but a site that expresses policy through
`queue_name` or `accounting_id` should not assume this endpoint enforces it.

Job scripts are likewise passed to the scheduler unchanged, so in-script
directives such as `#SBATCH` are honoured the same way they would be from a
login shell.

**Note:** Each dependency is a job id such as `123`, an array task such as
`123_4`, or a heterogeneous job component such as `123+1`. Job dependency options (`after`, `afterok`, `afternotok`, `afterany`) are scheduler-dependent. Not all schedulers support all dependency types. Unsupported dependency types may be silently ignored or cause an error depending on the scheduler adapter.

**Response (201 Created):**
```json
{
  "data": {
    "job_id": "12346",
    "cluster": "cluster1",
    "job_name": "my-job",
    "status": "queued",
    "native_state": "pending",
    ...
  }
}
```

**Example:**
```bash
curl -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "cluster": "cluster1",
    "script": {
      "content": "#!/bin/bash\necho Hello World",
      "workdir": "/users/alice/project"
    },
    "options": {
      "job_name": "test-job",
      "wall_time": 300
    }
  }' \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs
```

**Errors:**
- 400 - Missing `cluster`, `script.content` absent or not a string, `script`
  or `options` not an object, a non-integer `options.wall_time`,
  `options.native` that is not a flat array of strings or numbers, a
  `job_name`, `queue_name`, `accounting_id` or dependency job id outside the
  characters above, or an output or error path with a filename pattern other
  than those listed
- 403 - `script.workdir`, `options.output_path`, or `options.error_path` is
  outside the allowed roots or on the sensitive-path deny-list, is in `/tmp`
  or another temp directory (the job runs on a compute node with a `/tmp` of
  its own), or is in a directory everyone can write to without the sticky
  bit. A path given in `options.native` is held to the same rules. The scheduler writes those paths as you, so they are validated like
  any other write
- 404 - Cluster not found
- 413 - The request body exceeds `OOD_API_MAX_FILE_WRITE`; a large job script
  hits the same limit as a file write
- 415 - `Content-Type` is not `application/json`
- 422 - The scheduler rejected the job (bad queue, account, or resource
  request); the message carries the scheduler's own text
- 503 - Scheduler unreachable
- 501 - Not supported by this cluster's scheduler adapter

#### Test Job

Asks Slurm whether it would accept a job now, without submitting it. It takes
the same body as [Submit Job](#submit-job), makes the same checks, and runs
`sbatch` with the arguments a submission would use, plus `--test-only`, which
makes no job. Slurm judges the job's options and `#SBATCH` lines, not the rest
of the script, so a site rule that reads the script body may still refuse the
submission. A body with `options.native` is refused with 400.

```
POST /api/v1/jobs/test
Content-Type: application/json
```

**Response (200), when Slurm would accept the job:**
```json
{
  "data": {
    "slurm": "accept",
    "start_time": "2026-12-04T14:20:00-05:00",
    "partition": "gpu",
    "nodes": "gpu01",
    "processors": 4
  }
}
```

The start time is Slurm's estimate now, and jobs submitted later with a higher
priority can move it. `sbatch` is run with `SLURM_TIME_FORMAT=%s`, so it gives
the time as seconds since 1970, which mean the same whatever zone it runs in.
On a cluster with a `submit_host`, the command run there is
`env SLURM_TIME_FORMAT=%s` followed by the usual `sbatch` command, which a
site that limits what may run over that ssh connection has to allow, and a
shell function or alias named `sbatch` there is not used for a check. Where
the variable does not reach `sbatch`, such as through a site's own wrapper
that runs it over ssh, the time is read in the zone of the host ood-api runs
on. A field Slurm did not give is left out.

**Response (200), when Slurm would refuse it:**
```json
{
  "data": {
    "slurm": "refuse",
    "reason": "Invalid account or account/partition combination specified"
  }
}
```

Slurm judges the job against the nodes available now, so a job it refuses,
such as one that needs nodes that are down, may still be accepted and wait
when it is submitted.

`sbatch` is given only the script's lines up to its first command, which hold
every `#SBATCH` line it judges, under a plain `#!/bin/sh` and followed by
`exit 0`. If a check ever makes a
real job, because the site's `sbatch` ignores `--test-only`, that job runs
nothing and is cancelled at once, the audit log records
`check_submit_job_submitted`, and checks on that cluster return 422 until the
app restarts.

**Errors:** as for [Submit Job](#submit-job), except that Slurm's refusal is a
200, and 501 for a cluster whose scheduler is not Slurm. An error from the
check itself also has a `kind`, so a client can tell a job made by mistake
from a check that could not be made. Errors from the request as a whole,
such as a missing token, a body that is not valid JSON or a missing
`cluster`, have none.

| `kind` | Status | Meaning |
|---|---|---|
| `submitted` | 422 | The check made a real job. The body also has `job_id`, `null` if it could not be read, and `cancelled` |
| `turned_off` | 422 | Checks on this cluster are off, because one made a real job |
| `not_supported` | 501 | The cluster's scheduler is not Slurm |
| `unavailable` | 503 | Slurm could not be reached |
| `invalid` | 400, 403 or 404 | The request was refused before Slurm was asked, such as one with `options.native` |
| `failed` | 422 or 503 | The check failed some other way |

```json
{
  "error": "unprocessable_entity",
  "message": "Checking this job made a real one on cluster 'hpc': ...",
  "kind": "submitted",
  "job_id": "4300099",
  "cancelled": true
}
```

Over MCP, `check_submit_job` gives the same as its structured content on an
error result: `{"slurm": "error", "kind": ..., "message": ...}`, with `job_id`
and `cancelled` for `submitted`. There, a site that has not turned the tool on
gives the kind `disabled`.

#### Resubmit Job

```
POST /api/v1/jobs/:id/resubmit/check
POST /api/v1/jobs/:id/resubmit
```

Runs one of your finished jobs again with only its time limit, memory, CPUs
per task, tasks, nodes or GPUs changed. The script and options come from the
copy kept when the job was submitted through this API, or, for a job
submitted another way, from Slurm's own records where the site keeps job
scripts (`AccountingStoreFlags=job_script`) and Slurm records submit lines
(20.11 and later). A submit line with an option this doesn't read, script
arguments, `--wrap`, or `--export` other than `NONE` is refused rather than
guessed at. The `check` route shows what would run without
running it.

**Request body:**
```json
{
  "cluster": "cluster1",
  "changes": { "time": 7200, "memory": "16G" }
}
```

`time` is in seconds and `memory` a size such as `16G`. Memory and GPUs are
asked for in the form the original job used (per node, per CPU or per GPU;
`--gres`, `--gpus` or `--gpus-per-node`). Each change is at most twice the
original's, as are the core-hours and GPU-hours reserved and the CPUs and
GPUs taken together, and none goes past what the job's partition allows (its
time, nodes, CPUs on a node and memory on a node).
Jobs alike, with the same name in the same directory, are run again at most
three times a week, counted from Slurm's accounting, and not while an
earlier rerun is still queued or running. A site can lower the count and cap
the core-hours and GPU-hours of one rerun; see the installation guide.
Slurm's own QOS and account limits apply as to any job. Output and error
files whose names lack the job id (`%j`) get it, so the earlier run's are
kept. Files the script writes
itself are written again.

**Response (check):**
```json
{
  "data": {
    "cluster": "cluster1",
    "job_id": "789",
    "workdir": "/home/user/fit",
    "script": "#!/bin/bash\n...",
    "script_sha256": "...",
    "changes": { "time": { "from": 3600, "to": 7200 } },
    "partition": "batch",
    "account": null,
    "time_limit": 7200,
    "native": [],
    "sbatch_options": ["--time=0-02:00:00", "--partition=batch"],
    "output_path": "/home/user/fit/out.%j.txt",
    "error_path": "/home/user/fit/out.%j.txt",
    "core_hours": 8.0,
    "gpu_hours": 0.0,
    "reruns_this_week": 0,
    "reruns_allowed": 3,
    "script_verified": true,
    "source": "kept",
    "environment_kept": true,
    "plan_id": "3f1c..."
  }
}
```

The check runs every check a submission makes, so it refuses what the
resubmit would, and shows the output and error files as they will be given.
The resubmit route takes the check's `plan_id` in its body, beside `cluster`
and `changes`, and refuses with `plan_changed` if what it would run differs
from what the check showed.

The time limit and partition are the ones Slurm recorded for the job (with
the new time if changed), added last so they hold. A job with no time limit
recorded is refused, as its cost can't be bounded. `script_verified` is true
when the site has Slurm keep job scripts, the script matches Slurm's copy
exactly, and every option and submit field kept for the job is on the submit
line Slurm recorded for it. A job that asks for GPUs or CPUs per task
(`--gpus-per-task`, `--cpus-per-gpu` and similar) can't have its counts
changed this way.

`source` is `kept` or `slurm`. `environment_kept` is false for a job sbatch
submitted from a terminal: it ran with that terminal's environment (loaded
modules and variables), which Slurm doesn't keep, and the rerun starts
without it. The resubmit route returns 201 with the new job, as
Submit Job does, and the plan under `resubmitted`, without the script.

A refusal is 409 (403 for another user's job, 400 for invalid changes) with a
`kind`: `script_unavailable`, `script_changed`, `still_active`, `array`,
`heterogeneous`, `has_dependencies`, `resubmission_active`, `over_limit`,
`partition_limit`, `unsupported`, `plan_changed`, `forbidden` or `invalid`.

#### Cancel Job

Cancels a running or queued job.

```
DELETE /api/v1/jobs/:id?cluster=:cluster_id
```

**Parameters:**
- `id` (path) - Job identifier
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": {
    "job_id": "12345",
    "status": "cancelled"
  }
}
```

**Example:**
```bash
curl -X DELETE \
  -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs/12345?cluster=cluster1"
```

**Errors:**
- 400 - Missing `cluster` parameter, or an `id` that is not a job id
- 403 - The job belongs to another user
- 404 - Cluster or job not found
- 422 - The scheduler refused the cancellation
- 503 - Scheduler unreachable
- 501 - Not supported by this cluster's scheduler adapter

#### Hold Job

Places a queued job on hold, preventing it from being scheduled.

```
POST /api/v1/jobs/:id/hold?cluster=:cluster_id
```

**Parameters:**
- `id` (path) - Job identifier
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": {
    "job_id": "12345",
    "status": "queued_held"
  }
}
```

`status` is `queued_held` for a job that was waiting. Schedulers also accept a
hold on a job that has already started; that job keeps running, and `status`
reports what the scheduler says (for example `running`). Release behaves the
same way, answering `queued` for a waiting job.

**Example:**
```bash
curl -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs/12345/hold?cluster=cluster1"
```

**Errors:**
- 400 - Missing `cluster` parameter, or an `id` that is not a job id
- 403 - The job belongs to another user
- 404 - Cluster or job not found
- 422 - The scheduler refused the hold (a running job cannot be held)
- 503 - Scheduler unreachable
- 501 - Not supported by this cluster's scheduler adapter

#### Release Job

Releases a held job, allowing it to be scheduled again.

```
POST /api/v1/jobs/:id/release?cluster=:cluster_id
```

**Parameters:**
- `id` (path) - Job identifier
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": {
    "job_id": "12345",
    "status": "queued"
  }
}
```

**Example:**
```bash
curl -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs/12345/release?cluster=cluster1"
```

**Errors:**
- 400 - Missing `cluster` parameter, or an `id` that is not a job id
- 403 - The job belongs to another user
- 404 - Cluster or job not found
- 422 - The scheduler refused the release
- 503 - Scheduler unreachable
- 501 - Not supported by this cluster's scheduler adapter

### Historic Jobs

> **Slurm-mostly.** This is one of four capability areas — accounts, queues,
> cluster info, and job history — that depend on adapter features `ood_core`
> implements fully only for Slurm. On PBS Pro, LSF, Torque, or SGE these
> commonly return **501 `not_implemented`**. Handle that code; it means your
> site's scheduler, not a broken request.

The Historic Jobs API returns jobs from the scheduler's accounting database, including jobs that have already finished, which the regular jobs endpoint does not show. It lists any still queued or running too. On Slurm, a job's steps are not listed separately.

**Operator note:** Some adapters may call accounting APIs that return more than one user's jobs. The API always **filters results to the authenticated user** by matching `job_owner` to the current user (same behavior for the MCP `list_historic_jobs` tool). If your scheduler reports ownership in an unexpected format, users may see fewer rows than in raw `sacct`/`qstat` output.

#### List Historic Jobs

Returns the authenticated user's jobs from the accounting database of a specified cluster.

```
GET /api/v1/jobs/historic?cluster=:cluster_id[&days=:days]
```

**Parameters:**
- `cluster` (query, required) - Cluster identifier
- `days` (query, optional) - How many days back to look, from 1 to 90 (default 7)

At most the 5000 most recent jobs are listed. When there were more, the
response carries `left_out`, the number of earlier jobs not listed.

Some sites cap how many days one accounting query may cover. When the
cluster refuses the range asked for, it is read a week at a time. If an
older week then fails, the response carries `days_read`, the number of
recent days the list covers. A cluster that refuses even a week answers
501 with a message saying so.

**Response:**
```json
{
  "data": [
    {
      "job_id": "12340",
      "cluster": "cluster1",
      "job_name": "old-simulation",
      "job_owner": "alice",
      "status": "completed",
      "native_state": "completed",
      "queue_name": "batch",
      "accounting_id": "PAS1234",
      "submitted_at": "2024-01-10T08:00:00Z",
      "started_at": "2024-01-10T08:05:00Z",
      "wallclock_time": 3600,
      "wallclock_limit": 7200
    }
  ]
}
```

**Errors:**
- 400 - Missing `cluster` parameter
- 404 - Cluster not found
- **501 - Not supported by this cluster's scheduler adapter** (see note above), or the cluster keeps no job accounting, such as Slurm without slurmdbd
- 503 - Scheduler communication error

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs/historic?cluster=cluster1"
```

### Check My Jobs

> **Slurm only.** Only Slurm's accounting records what a job used, so only
> Slurm clusters are looked at. A cluster named in `cluster` that is not Slurm,
> or keeps no job accounting, is listed in `skipped` rather than failing the
> request.

Looks over the authenticated user's own finished jobs from the last few days
and returns the few things most worth changing: jobs that failed for memory or
time, and resources asked for but left unused. Repeats of one job (the same
name, partition and number of cores) are one item. What the findings say, and
the settings that tune them, are described in
[job efficiency findings](efficiency.md).

```
GET /api/v1/jobs/check[?cluster=:cluster_id][&days=:days][&include_sessions=true]
```

**Parameters:**
- `cluster` (query, optional) - One cluster. Without it, every Slurm cluster the user can see is looked at.
- `days` (query, optional) - How many days back to look, from 1 to 30 (default 7)
- `include_sessions` (query, optional) - `true` to look at interactive sessions too (default false)

**Response:**
```json
{
  "data": {
    "days": 7,
    "looked_at": 9,
    "clusters": ["cluster1"],
    "capped": [],
    "skipped": [],
    "sessions_left_out": 0,
    "left_out": 0,
    "items": [
      {
        "cluster": "cluster1",
        "job_name": "fit-curves",
        "job_ids": ["4300111", "4300109", "4300060", "4300058"],
        "runs": 4,
        "failed_ids": ["4300109", "4300058"],
        "findings": [
          {
            "rule": "out_of_memory",
            "strength": "strong",
            "failure": true,
            "summary": "It ran out of memory: it asked for 256M and reached 489M before Slurm stopped it.",
            "evidence": "A step ended CANCELLED BY 0 (stopped by Slurm) with its memory peak at or above the request. Memory requested 256M, peak 489M, from Slurm accounting.",
            "next_step": "The latest run, at 1G, completed; the script should ask for at least that. The script can be edited for that.",
            "suggestion": { "mem": "1G", "mem_per_cpu": "1G" },
            "unused": {},
            "rule_text": "Out of memory: the job or a step ended OUT_OF_MEMORY, ...",
            "source": "Slurm accounting"
          }
        ]
      }
    ]
  }
}
```

`looked_at` counts the finished jobs examined. `capped` lists each cluster
with more jobs in the window than the site's `check_max_jobs`, as
`{"cluster", "total", "looked_at"}`; the most recent were examined.
`skipped` names each cluster that could not be looked at, and
`sessions_left_out` counts interactive sessions left out because
`include_sessions` was not set. At most five items are returned, failures
first; `left_out` counts the further groups that had findings. In a finding,
`strength` is `strong` or `plain`, `failure` says whether the job ended
because of it, `suggestion` holds the request to change in the form the job
wrote it, and `unused` the resource left unused, summed over the group's runs.

**Errors:**
- 400 - `days` is not a whole number from 1 to 30, or is not valid UTF-8
- 404 - Cluster not found

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/jobs/check?days=14"
```

### Files

The Files API provides access to files on the cluster. Access is restricted to the directories the site allows in the Open OnDemand file browser, or, when the site has set no allowlist, to the user's home directory and the system temp directories. `/proc`, `/sys` and `/dev`, other than `/dev/shm`, are never served, whatever the site allows. Listing and reading are on by default; writing, creating and deleting are available only where the site has enabled `files_write`.

**Denied paths.** Within those roots, a few locations are refused and return
`403 forbidden`. Those in the first table are refused for both read and write:

| Path | Why |
|---|---|
| `~/.ssh` | SSH keys — write access would let a caller establish persistent login |
| `.bashrc`, `.zshrc`, `.profile`, and other shell init files | Executed on every login |
| `.bash_aliases` | Sourced by the stock Debian and Ubuntu `.bashrc` |
| `~/.config/ondemand` | This API's own token store, and its copies of the jobs it submitted |
| `~/ondemand/data/sys/ood-agent` | The assistant's conversation store (under `~/$OOD_PORTAL` when the portal sets it) |
| `~/.config/systemd/user` | User services survive the session |
| `~/.local/bin` | Precedes the system paths in `PATH` on current Fedora and Ubuntu, so a file here shadows a real command |
| `~/.gitconfig`, `~/.config/git` | `core.pager` and `core.sshCommand` run on the next git invocation |
| `~/.netrc` | Plaintext credentials, read by curl, ftp and git |
| `~/.config/autostart` | Launched on graphical login |
| `~/.forward` | `\|command` is executed by MTAs that honour it |
| `~/.pam_environment` | Read by PAM at session start where enabled |
| `~/bin`, `~/.bashrc.d`, `~/.config/environment.d`, `~/.config/fish` | On `PATH` or read at login |
| `.k5login`, `.rhosts`, `.shosts` | Decide who may log in as the user |
| `.xsession`, `.xinitrc`, `.xprofile`, `.zlogout`, `.logout`, `.Rprofile`, `.Renviron` | Run at session start or end, or by every R process |
| `~/.vnc`, `~/.jupyter`, `~/.config/jupyter`, `~/.local/etc/jupyter` | Run when a desktop or notebook session starts; Jupyter's config can hold the server's password hash |
| `~/.local/share/jupyter/runtime` | Running kernels' connection keys, which let their holder run code in the kernel |
| `~/.aws`, `~/.azure`, `~/.config/gcloud`, `~/.kube`, `~/.docker`, `~/.gnupg`, `~/.config/gh`, `~/.config/rclone`, `.git-credentials`, `.pgpass`, `.my.cnf` | Credentials for other services |
| `.npmrc`, `.pypirc`, `.vault-token`, the Hugging Face token (`~/.cache/huggingface/token`, `stored_tokens`, `~/.huggingface/token`), `~/.config/pip`, `~/.pip`, `~/.config/uv`, `.condarc` | Package index, Vault and model hub credentials; the package configs also name where later installs download code from |
| `~/.ipython/profile_*/security`, `~/.local/share/jupyter/notebook_secret` | ipyparallel's connection keys, and the key that marks notebooks as trusted |
| `remote.yaml` and `docker-config.json` in `~/.apptainer` and `~/.singularity`, their signing keys (`~/.apptainer/keys`, `~/.singularity/sypgp`), `~/.config/containers/auth.json` | Container registry and remote logins. The image caches beside them are not denied |
| `~/.mozilla`, `~/.config/google-chrome`, `~/.config/chromium`, `~/.config/BraveSoftware` | Browser profiles, with saved passwords and session cookies |
| `.bash_history`, `.zsh_history`, `.python_history`, `.psql_history`, `.mysql_history`, `.lesshst`, `.node_repl_history` | Histories, which hold passwords and tokens typed on a command line |
| `~/.irods`, `~/.globus`, `.globus-native-apps.cfg`, `.s3cfg`, `.boto`, `~/.config/hub`, `~/.kaggle`, `~/.cargo/credentials*`, `~/.gem/credentials`, `~/.m2/settings.xml`, `~/.terraform.d/credentials.tfrc.json`, `~/.mc`, `~/.oci`, `~/.claude`, `~/.codex`, `~/.local/share/keyrings`, `~/.password-store` | Credentials for data transfer, object stores, package registries, coding assistants and the desktop keyring |
| `connection.yml` and `*.passwd` in a Batch Connect session's output directory under the Dashboard's data root | The password to the running desktop or notebook |
| Files named `krb5cc_*` or `x509up_u*` in every allowed location, and `tkt<n>` in a temp directory | Kerberos ticket caches and grid proxies, which sit in `/tmp` by default |
| The inside of any `.git` directory or bare repository, anywhere | Hooks and config are code git runs later |

Those in the second table run as code when a program starts. They can be listed
and read, so an assistant can answer why a package will not import or a kernel
will not start, but not written, created or deleted:

| Path | Why |
|---|---|
| `~/.local/lib/python*/site-packages`, `~/.local/lib/pypy*/site-packages` | Comes ahead of the system's packages, so a module there replaces the real one, and its `.pth`, `usercustomize` and `sitecustomize` files run in every Python process |
| `~/R/*-library` | R's user library, ahead of the site library in the same way |
| `~/.ipython` | Every profile's config and startup files run when IPython or a kernel starts |
| `~/.local/share/jupyter` | Kernel specs, whose command starts a kernel |
| `~/.julia/config` | Run at every Julia start |
| `~/miniconda3`, `~/anaconda3`, `~/miniforge3`, `~/mambaforge` and `~/micromamba`, apart from their `envs` and `pkgs` | Put on `PATH`, sourced and run at login by conda's init |
| `etc/conda/activate.d` and `etc/conda/deactivate.d` anywhere in home | Run whenever a conda environment is activated or deactivated |
| Any other directory in an allowed location holding both `conda-meta` and `condabin`, apart from its `envs` and `pkgs` | A conda base installed under another name |
| An existing file with more than one hard link in a named conda install, `~/.conda`, or any directory below one holding `conda-meta` | conda links package files into every install that uses them, so changing one changes the base install's |
| `.pth` files in any `site-packages` in home, and `sitecustomize` or `usercustomize` anywhere in home | Run by Python at start in any environment |
| `~/.cargo/env`, `~/.nvm`, `.vimrc`, `~/.vim`, `~/.config/nvim`, `.emacs`, `~/.emacs.d`, `.tmux.conf`, `.screenrc`, `.hgrc`, `.curlrc`, `.wgetrc` | Read when the shell, an editor or a common tool starts, and can run commands |
| `.modulerc`, `.modulerc.lua`, `~/.lmod.d`, `~/.config/lmod`, `~/.spack`, `.mambarc`, `~/.config/matplotlib`, `~/.config/code-server`, `~/.local/share/code-server` | Read by module systems, Spack, mamba, matplotlib and code-server at start |
| Any `.vscode/tasks.json`, `.vscode/launch.json`, `.vscode/settings.json` or `*.code-workspace` | Commands and interpreters VS Code runs |
| Any project's `.ondemand/job_log.yml`, and its launchers' `.ondemand/launchers/*/form.yml` and `cache.json` | The Dashboard passes the logged job ids to the scheduler; a launcher's form and cache say what a launch submits |
| `~/ondemand/dev`, `~/ondemand/share` | Sandbox apps run as the user; shared apps are launched by other users |
| Under the Dashboard's data root, `batch_connect/db`, any `context.json` under `batch_connect`, and everything in a Batch Connect session's output directory | Session records hold job ids the Dashboard passes to the scheduler; `context.json` fills an app's form; a session's staged scripts run when it starts |

A write, a new file or a new directory is also refused in a directory everyone
can write to without the sticky bit. In a shared directory with the sticky
bit, such as `/tmp`, a new directory may be made but files go in a directory of
your own, and in a temp directory another user's directory is refused. Files
and directories the API creates in a temp directory are private to you.

Symlinks into any of these paths are refused too, and so are hardlinks to the
denied files. A recursive delete of a parent directory is refused
if one of the home paths above lies beneath it, so `~/.cache` cannot be
removed whole while a Hugging Face token is in it, nor `~/.local` while it
holds site-packages; their other subdirectories can be. A git repository inside a deleted tree is removed with it. A symlink that
belongs to another user is not followed when it is the last part of the path. The user can
still edit these files by other means; the restriction exists so that an agent
acting on untrusted input cannot establish access that outlives the session.

**Limits (configurable via environment variables):**

| Limit | Default | Environment Variable |
|-------|---------|---------------------|
| Maximum file read | 10 MB | `OOD_API_MAX_FILE_READ` |
| Maximum file write | 50 MB | `OOD_API_MAX_FILE_WRITE` |

Values must be specified in bytes. Example: To allow 100 MB uploads, set `OOD_API_MAX_FILE_WRITE=104857600`.

These limits apply to **MCP as well as REST**: the `read_file` tool honors `max_size` capped by `OOD_API_MAX_FILE_READ`, and `write_file` rejects bodies over `OOD_API_MAX_FILE_WRITE`. MCP clients see a tool error with a text message (for example payload too large), not an HTTP `413` response.

#### List Directory / Get File Info

List contents of a directory or get metadata for a single file.

```
GET /api/v1/files?path=:path
```

**Parameters:**
- `path` (query, required) - Path to list. Supports `~` expansion.

**Response (directory):**
```json
{
  "data": [
    {
      "path": "/home/alice/project/script.sh",
      "name": "script.sh",
      "directory": false,
      "size": 1234,
      "mode": 33188,
      "owner": "alice",
      "group": "users",
      "mtime": "2024-01-15T10:30:00Z"
    },
    {
      "path": "/home/alice/project/data",
      "name": "data",
      "directory": true,
      "size": null,
      "mode": 16877,
      "owner": "alice",
      "group": "users",
      "mtime": "2024-01-14T09:00:00Z"
    }
  ]
}
```

Every entry also carries `"symlink": true` or `false`, and `"target"`, which
is `null` except for a symlink. The responses to a write, a touch and a
directory creation describe the path in the same way. A symlink is described as the link itself:
`directory` is `false`, the size, owner and time are the link's own, and
`target` is the path written in the link. Nothing is reported about the thing
at that path. List or read the link's path to follow
it; that is where the access rules are applied to its target. Entries are
listed whether or not the user can read them.

**Response (single file):**
```json
{
  "data": {
    "path": "/home/alice/script.sh",
    "name": "script.sh",
    "directory": false,
    "size": 1234,
    "mode": 33188,
    "owner": "alice",
    "group": "users",
    "mtime": "2024-01-15T10:30:00Z"
  }
}
```

**Example:**
```bash
# List home directory
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files?path=~"

# Get info for specific file
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files?path=/home/alice/script.sh"
```

**Errors:**
- 400 - Missing `path`, a non-scalar `path`, or a `path` containing a null byte
  or invalid UTF-8
- 403 - Path outside the allowed roots, or on the sensitive-path deny-list
- 404 - Path not found

#### File Info

Describes a file without its content. The path is held to the same allowed
directories and deny list as reading a file, and the user's own links are
followed as every file operation follows them. A file that keeps changing
while it is looked at, such as a job's output being written, is refused with
503 rather than described by facts from two moments.

```
GET /api/v1/files/info?path=:path
```

**Response:**
```json
{
  "data": {
    "exists": true,
    "type": "file",
    "size": 1832,
    "mode": "0644",
    "executable": false,
    "modified": "2026-12-14T19:02:11Z",
    "binary": false,
    "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
  }
}
```

`type` is `file`, `directory` or `other`. `binary` and `sha256` are given for
files only. A file is `binary` when it holds a NUL byte or is not valid UTF-8;
for a file larger than `OOD_API_MAX_FILE_READ` only its first 8 KB are
judged, and `sha256` is left out. A path with nothing at it gives
`{"exists": false}`. A denied path is refused as it is for reading.

#### Read File

Read the contents of a file.

```
GET /api/v1/files/content?path=:path[&max_size=:bytes]
```

**Parameters:**
- `path` (query, required) - Path to the file
- `max_size` (query, optional) - Maximum number of bytes to read. A value above the server-configured limit (default 10 MB) is silently clamped to it rather than rejected. Useful for reading only the beginning of large files.

Note that `max_size` changes how an oversized file is handled: **without** it, a
file larger than the server limit returns `400`; **with** it, you get `200` and
a truncated body. The response carries no indication that truncation occurred,
so compare the byte count you received against the `max_size` you asked for if
that distinction matters.

**Response:**
- Content-Type: `application/octet-stream`
- Body: Raw file contents

**Errors:**
- 400 - Cannot read directory, not a regular file (FIFO, device node), file
  too large, or a non-numeric or zero `max_size` (exceeds configured max, default 10 MB)
- 403 - Permission denied or path not in allowed directories
- 404 - File not found

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files/content?path=~/script.sh"
```

#### Find Files

Find files and directories by name under a directory, searching its
subdirectories. Directories the site does not allow are skipped and counted,
links to directories are reported but not followed, and the search stops at
100 matches, 500 directories searched or 8 levels deep.

```
GET /api/v1/files/find?path=:path&name=:pattern
```

**Parameters:**
- `path` (query, required) - Directory to search
- `name` (query, required) - Shell pattern for the name, such as `*.out` or `results_*.csv`. It matches the name alone, with ASCII letters in either case, so it cannot contain `/`. `{a,b}` alternatives are supported, as long as the name expands to no more than 64 patterns; the name may be at most 255 bytes long. A `\{`, `\}` or `\,` is literal.
- `order` (query, optional) - `largest` or `newest`. Lists only files, biggest or most recently modified first, such as `name=*&order=largest` for the biggest files under `path`. The search does not stop at the first matches: it goes on up to its directory and depth limits and keeps the first matches in that order.

**Response:**
```json
{
  "data": {
    "matches": [
      {
        "path": "/home/alice/project/logs/run-13.out",
        "name": "run-13.out",
        "directory": false,
        "symlink": false,
        "target": null,
        "size": 2048,
        "mode": 33188,
        "owner": "alice",
        "group": "users",
        "mtime": "2024-01-15T10:30:00Z"
      }
    ],
    "found": 1,
    "truncated": false,
    "limits": [],
    "skipped": 0
  }
}
```

Each match is described as [List Directory](#list-directory--get-file-info)
describes an entry. `truncated` is `true` when the search stopped at one of
its limits, so a narrower directory would find more; with `order`, the files
it didn't reach may include bigger or newer ones. `limits` lists each limit
it reached, and is empty when it reached none: `matches` (it stopped at 100
matches), `directories` (it stopped after 500 directories) and `depth`
(directories more than 8 levels below `path` were not searched). `found` counts every match
the search reached, which with `order` can be more than the matches listed.
`largest` goes by a file's size as `ls -l` shows it, which for a sparse or
compressed file is not the space it takes from a quota. Files of the same
size or time are listed by path. Directories whose names start with a dot,
such as `.conda` or `.cache`, and everything below them are searched after
the others, so a search of a home directory reaches the user's own
directories before caches and package libraries use up its limits. `skipped` counts the
directories below `path` that could not be searched.

**Errors:**
- 400 - Missing `path` or `name`, a `name` that is empty, contains `/` or is
  not valid UTF-8, an `order` other than `largest` or `newest`, or a `path`
  that is not a directory
- 403 - `path` outside the allowed roots, or on the sensitive-path deny-list
- 404 - `path` not found

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files/find?path=~/project&name=*.out"
```

#### Write File

Write content to a file. Creates the file if it doesn't exist. By default, overwrites the file; use `append=true` to append instead. Parent directories are created automatically.

```
PUT /api/v1/files?path=:path[&append=true]
Content-Type: application/json
```

The body is written verbatim — it is not parsed as JSON. The header is a CSRF
control, not a parsing instruction; see
[Content-Type on writes](#content-type-on-writes).

**Parameters:**
- `path` (query, required) - Path to the file
- `append` (query, optional) - Set to `true` to append to the file instead of overwriting it

**Request Body:** Raw file contents (max 50 MB)

**Response:**
```json
{
  "data": {
    "path": "/home/alice/newfile.txt",
    "name": "newfile.txt",
    "directory": false,
    "size": 42,
    ...
  }
}
```

**Errors:**
- 400 - Cannot write to directory
- 403 - Permission denied or path not in allowed directories
- 415 - `Content-Type` is not `application/json`
- 413 - File too large (exceeds configured max, default 50 MB)
- 507 - The filesystem is full or the user is over quota

**Example:**
```bash
curl -X PUT \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  --data-binary @local_file.txt \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files?path=~/remote_file.txt"
```

#### Create Directory or Empty File

Create a directory, or an empty file.

```
POST /api/v1/files?path=:path&type=directory   # directory
POST /api/v1/files?path=:path&touch=true       # empty file
```

**Parameters:**
- `path` (query, required) - Path to create
- `type` (query) - Pass `directory` to create a directory
- `touch` (query) - Pass `true`, `1`, `yes` or `on` to create an empty file
  (like `touch(1)`). Case and surrounding whitespace are ignored, so `TRUE`
  also works. Any other value, including `false` and `0`, is treated as not
  requested.
  Creating a file **with content** is `PUT`, not `POST`.

One of `type=directory` or `touch=true` is required; a `POST` with neither
returns 400 `"Use PUT to write file contents"`. `touch` on an existing file
updates its mtime and leaves the contents alone.

**Response (201 Created):**
```json
{
  "data": {
    "path": "/home/alice/new_folder",
    "name": "new_folder",
    "directory": true,
    ...
  }
}
```

**Example:**
```bash
curl -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files?path=~/new_folder&type=directory"
```

**Errors:**
- 400 - Missing `path`, a null byte in `path`, a path already in use, or
  neither `type=directory` nor `touch` given (use `PUT` to write contents)
- 403 - Path outside the allowed roots, or on the sensitive-path deny-list
- 415 - `Content-Type` is not `application/json` (see [Authentication](#authentication))
- 507 - The filesystem is full or the user is over quota

#### Delete File or Directory

Delete a file or directory.

```
DELETE /api/v1/files?path=:path[&recursive=true]
```

**Parameters:**
- `path` (query, required) - Path to delete
- `recursive` (query, optional) - Set to `true` to delete non-empty directories

**Response:**
```json
{
  "data": {
    "path": "/home/alice/old_file.txt",
    "deleted": true
  }
}
```

**Errors:**
- 400 - Directory not empty (when `recursive` is not `true`); `path` missing,
  repeated or sent as an array, or containing a null byte
- 403 - Permission denied or path not in allowed directories
- 404 - Path not found

**Example:**
```bash
# Delete a file
curl -X DELETE \
  -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files?path=~/old_file.txt"

# Delete a directory recursively
curl -X DELETE \
  -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/files?path=~/old_folder&recursive=true"
```

### Environment Variables

The Environment Variables API exposes environment variables from the user's PUN process, filtered through a configurable allowlist. This is useful for scripts and automation that need to discover the runtime environment (loaded modules, scheduler settings, paths).

**Security:** Only variables matching the allowlist are exposed. See [Configuration](#environment-variable-allowlist) for details.

#### List Environment Variables

Returns all allowed environment variables as a flat key-value map, sorted alphabetically.

```
GET /api/v1/env[?prefix=:prefix]
```

**Parameters:**
- `prefix` (query, optional) - Filter to variables starting with this prefix. Applied after the allowlist (can only narrow results, never widen).

**Errors:**
- 400 - `prefix` was repeated or sent as an array (`?prefix[]=x`)

**Response:**
```json
{
  "data": {
    "HOME": "/home/alice",
    "MODULEPATH": "/opt/modules",
    "SLURM_VERSION": "23.02.6"
  }
}
```

**Example:**
```bash
# Get all allowed env vars
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/env

# Get only SLURM vars
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/env?prefix=SLURM_"
```

#### Get Single Environment Variable

Returns a single environment variable by name. Response shape differs from the bulk endpoint (uses `name` + `value` instead of a flat map).

```
GET /api/v1/env/:name
```

**Parameters:**
- `name` (path, required) - Variable name. Must be path-encoded if it contains non-standard characters.

**Response (200):**
```json
{
  "data": {
    "name": "HOME",
    "value": "/home/alice"
  }
}
```

**Errors:**
- 403 - Variable is not in the allowlist
- 404 - Variable is in the allowlist but not set in the environment

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/env/HOME
```

#### Environment Variable Allowlist

By default, the following variables are exposed:

**Prefix matches** (any variable starting with):
`SLURM_`, `PBS_`, `SGE_`, `LSB_`, `LMOD_`, `MODULE`, `OOD_`

**Exact matches:**
`HOME`, `USER`, `LOGNAME`, `SHELL`, `PATH`, `LANG`, `LC_ALL`, `TERM`, `HOSTNAME`, `SCRATCH`, `WORK`, `TMPDIR`, `CLUSTER`, `MANPATH`

Sites can override the allowlist by setting the `OOD_API_ENV_ALLOWLIST` environment variable:

```
OOD_API_ENV_ALLOWLIST=SLURM_*,PBS_*,HOME,USER,SCRATCH,CUSTOM_VAR
```

Rules:
- Entries ending in `*` are prefix matches (the `*` is stripped)
- A bare `*` entry is ignored (would match everything)
- All other entries are exact matches
- Matching is case-sensitive
- Setting this **replaces** the default allowlist entirely
- Setting to empty (`OOD_API_ENV_ALLOWLIST=`) exposes nothing
- Whitespace around entries is stripped; duplicates are ignored
- Variable names containing commas are not supported

**A credential-name deny pass runs first and cannot be overridden.** Names
containing `SECRET`, `TOKEN`, `PASSW`, `PASSPHRASE`, `CREDENTIAL`, `PRIVATE`,
`JWT`, `APIKEY`, `API_KEY`, `KEYRING`, `KEYFILE`, `KEYSTORE`, `BEARER`,
`OAUTH`, or `SIGNATURE` (case-insensitive) are never disclosed, even if you
list them explicitly. So are names ending in `_KEY`, `_PEM`, `_CERT`, `_PASS`,
`_PWD`, `_HMAC`, or `_REFRESH`.

Suffix handling differs by stem, and only `_KEY` is broadly covered: `MY_KEYS`
and `SLURM_KEY2` are refused while `SLURM_KEYWORD` is not, `X_CERTS` is refused
but `X_CERT2` is not, and the remaining stems match no suffix at all, so
`X_PASS2`, `X_PWDS`, `X_PEMS`, `X_HMACS` and `X_REFRESH2` are all allowed
through. Treat this pass as a backstop for an allowlist that is already
correct, not as the control — if a variable at your site holds a credential,
keep it out of the allowlist rather than relying on its name being caught.

This exists because the scheduler prefixes the default allowlist grants are
exactly where credentials appear — `SLURM_JWT` holds a bearer token for
`slurmrestd` and begins with the allowed `SLURM_` prefix, and these values
reach an LLM.

A listed-but-denied variable is absent from `GET /api/v1/env` and returns 403
from `GET /api/v1/env/:name`, with a message saying the name looks like a
credential. If your site genuinely needs to expose such a value, rename the
variable — there is no override.

**Production sites should review the default allowlist** and set `OOD_API_ENV_ALLOWLIST` explicitly if any `OOD_*` variables contain sensitive values.

### Accounts

> **Slurm-mostly.** This is one of four capability areas — accounts, queues,
> cluster info, and job history — that depend on adapter features `ood_core`
> implements fully only for Slurm. On PBS Pro, LSF, Torque, or SGE these
> return **501 `not_implemented`**. Handle that code; it means your site's
> scheduler, not a broken request. An empty list means you genuinely have
> none, which is why the two are distinguishable.

The Accounts API lists the scheduler accounts available to the authenticated user on a given cluster. This is useful for AI agents and scripts that need to discover valid `accounting_id` values before submitting jobs.

#### List Accounts

Returns all accounts available on the specified cluster.

```
GET /api/v1/accounts?cluster=:cluster_id
```

**Parameters:**
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": [
    {
      "name": "PAS1234",
      "qos": ["normal", "standby"],
      "cluster": "cluster1"
    }
  ]
}
```

**Errors:**
- 400 - Missing `cluster` parameter
- 404 - Cluster not found
- **501 - Not supported by this cluster's scheduler adapter** (see note above)
- 503 - Scheduler communication error

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/accounts?cluster=cluster1"
```

### Queues

> **Slurm-mostly.** This is one of four capability areas — accounts, queues,
> cluster info, and job history — that depend on adapter features `ood_core`
> implements fully only for Slurm. On PBS Pro, LSF, Torque, or SGE these
> return **501 `not_implemented`**. Handle that code; it means your site's
> scheduler, not a broken request. An empty list means you genuinely have
> none, which is why the two are distinguishable.

The Queues API lists the queues (partitions) available on a given cluster. This is useful for AI agents and scripts that need to discover valid `queue_name` values before submitting jobs.

#### List Queues

Returns all queues on the specified cluster.

```
GET /api/v1/queues?cluster=:cluster_id
```

**Parameters:**
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": [
    {
      "name": "batch",
      "allow_qos": ["normal"],
      "deny_qos": [],
      "allow_accounts": null,
      "deny_accounts": [],
      "tres": {}
    },
    {
      "name": "chem",
      "allow_qos": [],
      "deny_qos": [],
      "allow_accounts": ["chem", "chem-pi"],
      "deny_accounts": [],
      "tres": {},
      "access": { "you_can_submit": true, "accounts": ["chem"] }
    }
  ]
}
```

On Slurm, a partition that limits who may submit also has `access`:
`{"you_can_submit": true, "accounts": [...]}` with the user's accounts that
may submit there, or `{"you_can_submit": false, "why": "accounts"}`, where
`why` is `accounts` or `root_only`. Where the partition limits QoS, `qos`
gives the QoS each account may use there, such as `{"chem": ["gpu"]}`: Slurm
judges the job's QoS, which is the account's default unless the job names
one. When the user's accounts can't be looked up, `access` repeats the
partition's `allow_accounts` or `deny_accounts` instead. Partitions closed to
all of the user's groups aren't listed at all, as Slurm hides them. The account and
QoS rules are the ones the Dashboard uses to filter queues in interactive app
forms. This is what the partition's settings say: association limits, QoS
limits and the site's `job_submit` plugins can still refuse a job.

**Errors:**
- 400 - Missing `cluster` parameter
- 404 - Cluster not found
- **501 - Not supported by this cluster's scheduler adapter** (see note above)
- 503 - Scheduler communication error

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/queues?cluster=cluster1"
```

### Cluster Info

> **Slurm-mostly.** This is one of four capability areas — accounts, queues,
> cluster info, and job history — that depend on adapter features `ood_core`
> implements fully only for Slurm. On PBS Pro, LSF, Torque, or SGE these
> commonly return **501 `not_implemented`**. Handle that code; it means your
> site's scheduler, not a broken request.

The Cluster Info API returns resource utilization for a given cluster, including active and total counts for nodes, processors, and GPUs. This is useful for AI agents that need to reason about cluster load before submitting jobs.

#### Get Cluster Info

Returns resource utilization for the specified cluster.

```
GET /api/v1/cluster_info?cluster=:cluster_id
```

**Parameters:**
- `cluster` (query, required) - Cluster identifier

**Response:**
```json
{
  "data": {
    "active_nodes": 150,
    "total_nodes": 200,
    "active_processors": 4800,
    "total_processors": 6400,
    "active_gpus": 32,
    "total_gpus": 64
  }
}
```

**Errors:**
- 400 - Missing `cluster` parameter
- 404 - Cluster not found
- **501 - Not supported by this cluster's scheduler adapter** (see note above)
- 503 - Scheduler communication error

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/cluster_info?cluster=cluster1"
```

### Interactive Sessions

The user's interactive app sessions and the interactive apps the site offers,
as the Dashboard records and lists them. Nothing here starts, stops or
connects to a session; each answer gives the Dashboard page where the user
does that. A session's connection details, which hold its password, are never
read.

#### List Interactive Sessions

The user's 20 most recent sessions, newest first. A session's `status` comes
from the scheduler; a job the scheduler no longer lists is `completed`, and a
status that could not be found out is `unknown`.

```
GET /api/v1/sessions
```

**Response:**
```json
{
  "data": [
    {
      "id": "4f1c2a8e-5b1d-4c39-9b0e-2f6d8a1e7c42",
      "app": "sys/jupyter",
      "title": "Jupyter Notebook",
      "cluster": "cluster1",
      "job_id": "12345",
      "status": "running",
      "created_at": "2024-01-15T10:30:00Z",
      "page": "/pun/sys/dashboard/batch_connect/sessions"
    }
  ]
}
```

`page` is the Dashboard page where the user connects to or deletes the
session. A user with no sessions gets an empty list.

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/sessions
```

#### List Interactive Apps

The interactive apps installed as system apps, each sub-app listed on its own
as the Dashboard lists it.

```
GET /api/v1/interactive_apps
```

**Response:**
```json
{
  "data": [
    {
      "token": "sys/jupyter",
      "title": "Jupyter Notebook",
      "description": "Launch a Jupyter Notebook server on a compute node.",
      "fields": ["Partition", "Number of hours", "Number of cores"],
      "form_computed": false,
      "page": "/pun/sys/dashboard/batch_connect/sys/jupyter/session_contexts/new"
    }
  ]
}
```

`fields` names what the app's form asks for, leaving out fields the site
fixed to one value. `form_computed` is true for a form the Dashboard builds
from a template (`form.yml.erb`), which only the Dashboard can render; its
`fields` is then empty, and its page shows the options. `page` is where the
user fills in the form and starts a session. A site with no interactive apps
returns an empty list.

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/interactive_apps
```

### Software

The software installed as environment modules, as the Dashboard's Module
Browser shows it: each cluster's Lmod spider file in `OOD_MODULE_FILE_DIR`.
Hidden modules are left out.

#### List Software

```
GET /api/v1/software[?name=:name][&cluster=:cluster_id]
```

**Parameters:**
- `name` (query, optional) - Part of a module name, such as `python` or `cuda`. Case and punctuation are ignored, so `pytorch` finds `py-torch`. Without it, every module is listed.
- `cluster` (query, optional) - Only this cluster. Without it, every cluster that runs jobs.

**Response:**
```json
{
  "data": {
    "modules": [
      {
        "name": "python",
        "versions": [
          { "cluster": "cluster1", "version": "3.12.4", "prerequisites": [["gcc/12.3.0"], ["intel/2024.1"]] },
          { "cluster": "cluster1", "version": "3.11.9", "prerequisites": [["gcc/12.3.0"]] }
        ]
      }
    ],
    "more": 0,
    "unlisted": []
  }
}
```

An exact name match comes first, then names that start with `name`, then the
rest, up to 40 module names; `more` counts the names past that. Versions are
newest first. Each entry in `prerequisites` is a set of modules that must be
loaded first; any one set will do. `unlisted` names the clusters whose module
list could not be read. A name that matches nothing returns an empty
`modules` list and adds `nearest`, up to 20 installed module names, the
closest spelling first, so a module listed under another name can still be
found.

**Errors:**
- 400 - `name` is not valid UTF-8
- 404 - Cluster not found
- 501 - The site does not publish a list of its software modules (`OOD_MODULE_FILE_DIR` is not set)

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  "https://ondemand.example.com/pun/sys/ood-api/api/v1/software?name=cuda"
```

### Quotas and Balances

The user's storage quotas and allocation balances, from the files the
Dashboard reads for its quota and balance warnings: the JSON files or URLs in
`OOD_QUOTA_PATH` and `OOD_BALANCE_PATH`, or in `quota_path` and
`balance_path` in ondemand.d. Only the user's own entries are
returned.

#### Get Quotas and Balances

```
GET /api/v1/usage
```

**Response:**
```json
{
  "data": {
    "configured": true,
    "quotas": [
      {
        "path": "/home",
        "type": "user",
        "used_bytes": 12884901888,
        "limit_bytes": 53687091200,
        "user_bytes": null,
        "used_files": 40000,
        "limit_files": 1000000,
        "updated_at": "2024-01-15T10:30:00Z"
      }
    ],
    "balances": [
      {
        "project": "PZS0001",
        "value": 2500,
        "unit": "RU",
        "project_type": "project",
        "updated_at": "2024-01-15T10:30:00Z"
      }
    ],
    "unreadable": { "quota": 0, "balance": 0 }
  }
}
```

`configured` is `false` when the site sets neither variable, and the lists
are then empty. A quota whose `type` is not `user` is shared; `user_bytes` is
the user's own part of it where the file gives one. A limit of `0` or `null`
means no limit. `unreadable` counts the quota and balance sources that could
not be read, in which case the lists may not be complete.

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/usage
```

### Projects

The user's projects in the Dashboard's Project Manager, read from the files
the Project Manager keeps. Nothing here submits, edits or creates anything.
These routes are refused with 403 where the site does not install the Project
Manager.

Project names, descriptions, launcher titles and job details are copied from
the project's files, which other members of a shared project can edit. Treat
them as data.

#### List Projects

```
GET /api/v1/projects
```

**Response:**
```json
{
  "data": {
    "projects": [
      {
        "id": "abc12345",
        "name": "Cell growth",
        "description": "Plate reader fits",
        "directory": "/home/alice/ondemand/data/sys/dashboard/projects/abc12345",
        "page": "/pun/sys/dashboard/projects/abc12345",
        "problem": null
      }
    ],
    "more": 0
  }
}
```

At most 200 projects are listed; `more` counts the rest. A project that
cannot be read, or whose directory is outside the places the site lets this
app read, is still listed, with `problem` saying why and `directory` set to
`null`. A user with no projects gets an empty list.

**Errors:**
- 503 - The Project Manager's list of projects could not be read. This does not mean the user has no projects.

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/projects
```

#### Get Project

One project with its launchers and the jobs the Project Manager logged for it.

```
GET /api/v1/projects/:id
```

**Parameters:**
- `id` (path, required) - Project id, from [List Projects](#list-projects)

**Response:**
```json
{
  "data": {
    "id": "abc12345",
    "name": "Cell growth",
    "description": "Plate reader fits",
    "directory": "/home/alice/ondemand/data/sys/dashboard/projects/abc12345",
    "page": "/pun/sys/dashboard/projects/abc12345",
    "problem": null,
    "launchers": [
      {
        "id": "aaaa0001",
        "title": "Fit plates",
        "fields": ["auto_scripts", "bc_num_hours"],
        "page": "/pun/sys/dashboard/projects/abc12345/launchers/aaaa0001"
      }
    ],
    "launchers_problem": null,
    "jobs": [
      {
        "job_id": "102",
        "cluster": "cluster1",
        "job_name": "fit",
        "last_known_status": "queued",
        "status": "running",
        "submitted_at": "2024-01-15T10:30:00Z"
      }
    ],
    "jobs_problem": null,
    "more_jobs": 0
  }
}
```

Launchers are listed oldest first, at most 50, each with the ids of the fields
its form asks for. A launcher's defaults and choices are worked out by the
Dashboard when its page is shown, so they are not given. Jobs are newest
first, at most 50, with `more_jobs` counting older ones. `last_known_status`
is what the Project Manager last saw and `status` is the job's status now
from the scheduler, or `unknown` where the scheduler could not say.
`launchers_problem` and `jobs_problem` say why either list could not be read.
A project with a `problem` has empty lists.

**Errors:**
- 404 - The user has no project with this id
- 503 - The Project Manager's list of projects could not be read

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/projects/abc12345
```

#### Get Launcher Page

The Dashboard page for one of a project's launchers, where the user checks
its form and presses Launch. This submits nothing.

```
GET /api/v1/projects/:id/launchers/:launcher_id
```

**Parameters:**
- `id` (path, required) - Project id
- `launcher_id` (path, required) - Launcher id, from [Get Project](#get-project)

**Response:**
```json
{
  "data": {
    "id": "aaaa0001",
    "title": "Fit plates",
    "fields": ["auto_scripts", "bc_num_hours"],
    "page": "/pun/sys/dashboard/projects/abc12345/launchers/aaaa0001",
    "project_id": "abc12345",
    "project_name": "Cell growth",
    "submitted": false
  }
}
```

**Errors:**
- 403 - The project's directory is outside the places the site lets this app read (the project's `problem` in [List Projects](#list-projects))
- 404 - No such project, or no such launcher in it
- 503 - The Project Manager's list of projects, the project's own files, or the launcher's form could not be read

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/projects/abc12345/launchers/aaaa0001
```

### Context

The Context API provides site-specific agent context from markdown files in the configured context directory. This is useful for AI agents that need to understand site-specific policies, guidelines, and conventions.

#### Get Context

Returns the contents of all `*.md` files in the context directory
(`/etc/ood/config/agents.d/` by default), sorted by filename and joined with
blank lines.

The contents are not returned verbatim. Each fragment is preceded by an
`<!-- Source: <filename> -->` marker so a reader can tell which file said
what, and any such marker appearing *inside* a fragment is defanged, so one
file cannot impersonate another. Leading and trailing whitespace is stripped
from each fragment. A file larger than `OOD_API_MAX_CONTEXT_BYTES` (256 KB by
default) is replaced with a short note rather than served, and a file that
cannot be read — wrong permissions, a broken symlink — is skipped rather than
failing the whole request.

Every user's assistant reads these files as the site's policy, so in
production, and whenever the app is behind a portal, the directory and each
file must be owned by root and writable by neither its group nor everyone. A file that is not is replaced with a short
note saying it was omitted, and a directory that is not is served as that
note alone; each case is also logged with `op=read_context status=skipped`.

```
GET /api/v1/context
```

**Response:**
```json
{
  "data": {
    "content": "# Site Policies\n\nAll jobs must specify an accounting ID.\n..."
  }
}
```

If the context directory does not exist or contains no markdown files, the response returns an empty context string.

**Configuration:**

| Variable | Default | Description |
|----------|---------|-------------|
| `OOD_API_CONTEXT_PATH` | `/etc/ood/config/agents.d` | Path to directory containing site-specific agent context files (*.md) |
| `OOD_API_MAX_CONTEXT_BYTES` | `262144` (256 KB) | Per-file cap. A larger fragment is replaced with a note rather than served. |
| `OOD_API_MAX_CONTEXT_TOTAL_BYTES` | `1048576` (1 MB) | Cap across all fragments together. The per-file cap alone bounds nothing when there are many files. |

**Example:**
```bash
curl -H "Authorization: Bearer $TOKEN" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/context
```

## Error Handling

The API uses standard HTTP status codes:

| Code | Meaning |
|------|---------|
| 200 | Success |
| 201 | Created (job submitted, directory created) |
| 400 | Bad Request (missing/invalid parameters; also an oversized file **read** — see note) |
| 401 | Unauthorized (missing/invalid token) |
| 403 | Forbidden (permission denied, path not allowed) |
| 404 | Not Found (resource doesn't exist) |
| 413 | Payload Too Large (any request body exceeds the size limit, including a job script) |
| 415 | Unsupported Media Type (a write other than `DELETE` did not send `Content-Type: application/json`) |
| 422 | Unprocessable Entity (job submission/cancellation failed) |
| 500 | Internal Server Error |
| 501 | Not Implemented (the site's scheduler adapter does not support the operation) |
| 503 | Service Unavailable (the scheduler could not be reached, the filesystem reported an I/O error or a stale handle, the Project Manager's files could not be read, or the site's settings could not be understood and the API is off: `misconfigured`) |
| 507 | Insufficient Storage (no space left on device, disk quota exceeded, or file too large for the filesystem) |

> **413 applies to writes only.** `PUT /api/v1/files` returns 413
> `payload_too_large` when the request body exceeds `OOD_API_MAX_FILE_WRITE`.
> Reading a file larger than `OOD_API_MAX_FILE_READ` returns **400
> `bad_request`**, not 413. Pass `max_size` to read a prefix of a large file
> instead.

**Error Response Format:**
```json
{
  "error": "not_found",
  "message": "Cluster not found"
}
```

**Error Types:**

| Error | HTTP Code | Description |
|-------|-----------|-------------|
| `bad_request` | 400 | Missing or invalid parameters |
| `unauthorized` | 401 | Invalid or missing API token |
| `forbidden` | 403 | Permission denied or path not in allowed directories |
| `not_found` | 404 | Resource not found |
| `payload_too_large` | 413 | Write body exceeds the maximum size limit (writes only; an oversized read returns `bad_request`) |
| `unsupported_media_type` | 415 | A `POST`/`PUT`/`PATCH` did not send `Content-Type: application/json` (`DELETE` is exempt) |
| `unprocessable_entity` | 422 | Request understood but could not be processed |
| `not_implemented` | 501 | The site's scheduler adapter does not support this operation |
| `service_unavailable` | 503 | The scheduler could not be reached, the filesystem reported an I/O error or a stale handle, or the Project Manager's files could not be read |
| `misconfigured` | 503 | The site's settings could not be understood, so the API is switched off until they are fixed |
| `internal_error` | 500 | Something unexpected failed; the PUN log has an `op=unhandled_error` line |
| `insufficient_storage` | 507 | The write could not be stored: no space left on device, disk quota exceeded, or file too large for the filesystem |

## Examples

### Python Example

```python
import requests

BASE_URL = "https://ondemand.example.com/pun/sys/ood-api"
TOKEN = "your-jwt-here"  # an IdP-issued JWT; see Authentication

headers = {
    "Authorization": f"Bearer {TOKEN}",
    "Content-Type": "application/json"
}

# List clusters
response = requests.get(f"{BASE_URL}/api/v1/clusters", headers=headers)
clusters = response.json()["data"]
print(f"Available clusters: {[c['id'] for c in clusters]}")

# Submit a job
job_data = {
    "cluster": "cluster1",
    "script": {
        "content": "#!/bin/bash\necho 'Hello from API'",
        "workdir": "/users/alice/project"
    },
    "options": {
        "job_name": "api-test",
        "wall_time": 300
    }
}

response = requests.post(
    f"{BASE_URL}/api/v1/jobs",
    headers=headers,
    json=job_data
)

if response.status_code != 201:
    raise SystemExit(f"Submit failed ({response.status_code}): {response.json()['message']}")

job = response.json()["data"]
print(f"Submitted job: {job['job_id']}")

# Check job status
job_id = job["job_id"]
response = requests.get(
    f"{BASE_URL}/api/v1/jobs/{job_id}?cluster=cluster1",
    headers=headers
)
status = response.json()["data"]["status"]
print(f"Job {job_id} status: {status}")

# Cancel job
response = requests.delete(
    f"{BASE_URL}/api/v1/jobs/{job_id}?cluster=cluster1",
    headers=headers
)
print(f"Job cancelled: {response.json()['data']['status']}")
```

### Shell Script Example

```bash
#!/bin/bash

BASE_URL="https://ondemand.example.com/pun/sys/ood-api"
TOKEN="your-jwt-here"      # an IdP-issued JWT; see Authentication

# List clusters
echo "Available clusters:"
curl -s -H "Authorization: Bearer $TOKEN" \
  "$BASE_URL/api/v1/clusters" | jq '.data[].id'

# Submit a job
JOB_RESPONSE=$(curl -s -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "cluster": "cluster1",
    "script": {
      "content": "#!/bin/bash\nsleep 60\necho done"
    },
    "options": {
      "job_name": "api-test",
      "wall_time": 300
    }
  }' \
  "$BASE_URL/api/v1/jobs")

JOB_ID=$(echo $JOB_RESPONSE | jq -r '.data.job_id')
echo "Submitted job: $JOB_ID"

# Poll for completion.
#
# Two ways this loop ends: the job reports `completed`, or it ages out of the
# scheduler's active queue and the endpoint starts returning 404. Handle both,
# or the loop never exits. Keep the interval generous — there is no rate
# limiting, and a tight loop hammers the scheduler for every user on the host.
while true; do
  BODY=$(curl -s -w '\n%{http_code}' -H "Authorization: Bearer $TOKEN" \
    "$BASE_URL/api/v1/jobs/$JOB_ID?cluster=cluster1")
  CODE=$(printf '%s' "$BODY" | tail -n1)
  STATUS=$(printf '%s' "$BODY" | sed '$d' | jq -r '.data.status // empty')

  if [ "$CODE" = "404" ]; then
    echo "Job finished and aged out of the queue."
    break
  elif [ "$CODE" != "200" ]; then
    echo "Error querying job (HTTP $CODE)" >&2
    exit 1
  fi

  echo "Job status: $STATUS"
  [ "$STATUS" = "completed" ] && { echo "Job finished!"; break; }

  sleep 30
done

# Whether it succeeded is a separate question — the API reports scheduler
# state, not exit status. Read the job's output to find out:
#   curl -H "Authorization: Bearer $TOKEN" \
#     "$BASE_URL/api/v1/files/content?path=$OUTPUT_PATH"
```

## Application tokens

For sites using Google OIDC or other IdPs that don't publish a JWKS endpoint with verifiable access tokens, ood-api can manage its own tokens. Enable this mode with `app_tokens: true` in the app's `config.yml`, or with the environment variable below; [the install guide](installation.md#where-environment-variables-go) says where variables go:

```
OOD_API_APP_TOKENS=true
```

With this set, **every request to `/api/v1/*` and to `/mcp`** must carry a valid token issued by the Dashboard plugin, in the `X-OOD-API-Token` header:

```
X-OOD-API-Token: <token>
```

Without the flag, this header is ignored and the JWT flow in [Authentication](#authentication) applies.

**The token goes in `X-OOD-API-Token`, not `Authorization`.** Apache owns the
`Authorization` header: when configured for bearer validation
(`AuthType auth-openidc`) it consumes that header for the IdP's
JWT, leaving nowhere for a second credential. Giving app tokens their own
header lets a client satisfy both layers on one request, and is what allows MCP
clients to use app tokens at all.

**Application tokens do not replace Apache's auth**; they are an additional
credential on top of it, one per client and revocable on its own. They are
not an independent second factor, since anyone signed in as the user can
create one. A request must still get past Apache, either with an OIDC
**session cookie** (OOD's default `AuthType openid-connect`) or with a bearer
JWT (`AuthType auth-openidc`). A request carrying only `X-OOD-API-Token` and
nothing Apache accepts is rejected — or 302-redirected to your IdP — before it
ever reaches ood-api.

### Generating a Token

1. Log in to Open OnDemand in a browser
2. Go to `/pun/sys/dashboard/settings/api_tokens`
3. Enter a descriptive name for your token (e.g., "My Script", "CI Pipeline")
4. Click **Generate Token**
5. **Copy the token immediately** - it will only be shown once

### Using a Token

From inside the browser session (Dashboard JS, browser extension, fetch from a bookmarklet), send the token in `X-OOD-API-Token` — the session cookie rides along automatically:

```js
fetch('/pun/sys/ood-api/api/v1/clusters', {
  headers: { 'X-OOD-API-Token': 'YOUR_TOKEN_HERE' }
})
```

### Using a Token from a Terminal or Script

From a terminal or CI job, pass **both** something Apache accepts and the app token. With OOD's default session-cookie auth, grab the OIDC session cookie from your browser once (DevTools → Application → Cookies → `mod_auth_openidc_session`), then:

```bash
curl -H "Cookie: mod_auth_openidc_session=YOUR_SESSION_COOKIE" \
     -H "X-OOD-API-Token: YOUR_TOKEN_HERE" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/clusters
```

At a site running `AuthType auth-openidc`, use a JWT for Apache instead of the cookie — the two headers do not conflict:

```bash
curl -H "Authorization: Bearer YOUR_JWT" \
     -H "X-OOD-API-Token: YOUR_TOKEN_HERE" \
  https://ondemand.example.com/pun/sys/ood-api/api/v1/clusters
```

### Using a Token with MCP

MCP clients send the same header. With Claude Code:

```bash
claude mcp add ood-hpc --transport http \
  --header "Authorization: Bearer YOUR_JWT" \
  --header "X-OOD-API-Token: YOUR_TOKEN_HERE" \
  https://ondemand.example.com/pun/sys/ood-api/mcp
```

A client that cannot set a custom header cannot use app tokens; such sites should rely on Apache-level auth alone.

### Session lifetime

When Apache is gating with a **session cookie**, that cookie is valid for the configured OIDC session lifetime — by default 8 hours inactivity / 8 hours max (see `OIDCSessionInactivityTimeout` and `OIDCSessionMaxDuration` in `ood_portal.yml`). Refresh it by logging in again when it expires. The app token has its own expiry, set when it is created and shown on the token page.

For unattended CI or long-running jobs, prefer a JWT alone, which does not depend on a browser session.

### Token Storage

Tokens are stored in the user's home directory at `~/.config/ondemand/tokens.json` with `600` permissions (readable only by the owner). Each token includes:

- Unique ID
- User-defined name
- SHA-256 digest of the token (the token itself is not stored)
- Expiry timestamp
- Creation timestamp
- Last used timestamp

### Revoking Tokens

Tokens can be revoked on the same page. Revoked tokens are immediately invalidated.

## Security Considerations

Every request runs as the authenticated user inside their PUN, so the API grants
no privilege the user does not already have. What it *does* constrain — the path
allowlist, the denied paths inside `$HOME`, size limits, the environment
allowlist, audit logging, the tools a site has enabled — and what it
deliberately does not — no rate limiting, no per-user enablement — is
documented in the README's
**[SECURITY.md](../SECURITY.md)**. Read that before
deploying.

API-specific details not covered there:

- Application tokens are 64-character hex strings (256 bits of entropy). Only
  their SHA-256 digests are stored, at `~/.config/ondemand/tokens.json` with
  mode `600`, and compared in constant time. A token is shown once, when it is
  created.
- A token carries no scope: it authenticates the user, and the request then has
  everything that user has. Revoke on the API Tokens page.
- A token expires. The lifetime is chosen when it is created (30, 90 or 365
  days, within the site's maximum), and a request with an expired token gets
  the same 401 as an unknown one. The token page shows each token's expiry.
- Use HTTPS. Bearer credentials in a URL query string are never accepted; they
  belong in headers.
