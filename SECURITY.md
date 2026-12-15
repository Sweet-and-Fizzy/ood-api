# Security

## The threat this app is built around

ood-api runs inside Open OnDemand's per-user NGINX (PUN) as the authenticated
user. It grants no privilege that user does not already have — they can edit any
file it touches, and submit any job it submits, from a shell.

What changes is **who can drive those capabilities**. The same operations are
exposed to an LLM through the MCP endpoint, and an agent reading a file, a job
script, a log, or a webpage can be talked into acting on content that did not
come from the user. That is the case the controls below are built for: not a
malicious user, who needs none of this, but an agent acting on injected input.

The file tools are built to prevent **access that outlives the session**. An
agent can be induced to do something unwanted right now; through the file tools
it should not be able to leave itself a way back in by adding an SSH key,
writing a shell init file, or reading the token store.

**Job submission is outside that guarantee.** A job script is arbitrary code
that the scheduler runs as the user, on a node that at most sites mounts the
same home directory. A submitted script can write `~/.ssh/authorized_keys`, or
anything else the user can, and none of the path controls below apply to what a
running job does. While job submission is available to an agent, treat the
agent as able to run code as the user. What stands between injected input and a
submitted job is, first, the site's choice to enable it at all: job submission
is off in a fresh install. Where it is on, the remaining safeguard is the
client's approval step. `submit_job` is annotated as destructive and
open-world so that MCP clients ask before calling it, and the audit log
records a SHA-256 digest of every submitted script.

Where a file control looks over-cautious for a user who has a shell anyway,
the first paragraph is why.

## What the app can do

Reported plainly, because a deployer should know what they are installing.

It reads, writes, deletes, finds and lists files in the user's space; creates
directories; submits, cancels, holds and releases scheduler jobs through
`ood_core`, and reads their accounting records; reads an allowlisted slice of
the process environment; and serves site policy fragments from
`/etc/ood/config/agents.d`. It also reads, as the user, what the Dashboard
keeps or reads for them: their interactive app sessions and the site's
interactive app forms, the site's Lmod spider files for the software list, the
quota and balance files the Dashboard's quota and balance settings name, and
the Project Manager's files for the user's projects. It never reads a
session's connection details, which hold its password. The same operations are
available over REST and as MCP tools: 21 on a fresh install, 29 with
everything enabled.

The app runs no shell, and its own settings file is plain YAML that nothing
evaluates. It makes one kind of outbound network call: when the quota or
balance setting names an `http` or `https` URL, as the Dashboard allows, the
quota and balance tool fetches that URL with a GET request, with connect and
read time limits and a cap on the response size. With only file
paths there, it makes none. To list software it parses each cluster's spider
file in a short-lived child process, which exits once it has returned the
module list. To follow the Dashboard's file allowlist it reads the site's
`/etc/ood/config/ondemand.d` files as the Dashboard does, which means running
the ERB in them; in production only root-owned files there are read. Scheduler interaction goes through
`ood_core`'s adapters, which use argv-form process spawning rather than a shell.
The jobs it submits are shell scripts and are not constrained by any of this.

## The controls, and how to check them

Each of these is a claim you can verify. The test files named are the ones that
would fail if the control were removed.

**Path confinement.** If the site sets a file allowlist for the Dashboard
(`OOD_ALLOWLIST_PATH`, including in the Dashboard's own env file, or
`allowlist_path` in `ondemand.d`), file access is
confined to exactly those paths, so the API and the file browser follow one
policy. With no allowlist it is confined to `$HOME`, `/tmp` and `Dir.tmpdir`.
Whatever the allowlist says, `/proc`, `/sys` and `/dev` (other than
`/dev/shm`) are never served, nor are those filesystems wherever else they are
mounted, since `/proc` shows the environment and open files of the user's own
processes (`test/handlers/files_test.rb`).

Within `$HOME`, a deny-list refuses:

- shell init and logout files (`.bashrc`, `.zshrc`, `.profile` and their
  variants, `.bash_aliases`, `.bashrc.d`, `.config/fish`,
  `.config/environment.d`), and X session files;
- `~/.ssh`, `~/.k5login`, `~/.rhosts`, `~/.forward`, `~/.pam_environment`;
- directories on the default `PATH` (`~/bin`, `~/.local/bin`);
- `~/.gitconfig` and `~/.config/git`;
- anything inside a `.git` directory, and any file named `.git`, in every
  allowed location and not only under `$HOME`. Hooks and config there run
  with every git command;
- Jupyter's config directories (`~/.jupyter`, `~/.config/jupyter`,
  `~/.local/etc/jupyter`), running kernels' connection keys
  (`~/.local/share/jupyter/runtime`), R's `.Rprofile` and `.Renviron`, and
  VNC's startup files, plus `~/.config/autostart` and `~/.config/systemd/user`;
- credential stores (`.netrc`, `.git-credentials`, `.pgpass`, `.my.cnf`,
  `.aws`, `.azure`, `.config/gcloud`, `.kube`, `.docker`, `.gnupg`,
  `.config/gh`, `.config/rclone`, `.npmrc`, `.pypirc`, `.vault-token`, the
  Hugging Face token, pip's, uv's and conda's config, ipyparallel's connection
  keys, Jupyter's notebook-trust key, and the registry logins and keys of
  Apptainer, Singularity and Podman, browser profiles, shell and interpreter
  histories, and the credentials of iRODS, Globus, S3, boto, hub, Kaggle,
  Cargo, RubyGems, Maven, Terraform, MinIO's `mc`, Oracle Cloud, Claude Code,
  Codex, the desktop keyring and `pass`);
- the app's own token store and its copies of the jobs it submitted.

In every allowed location, not only `$HOME`, it also refuses Kerberos ticket
caches and grid proxies by file name (`krb5cc_*` and `x509up_u*` anywhere,
`tkt<n>` in a temp directory), and a Batch Connect session's `connection.yml`
and `*.passwd` files under the Dashboard's data root.

Code that runs when a program starts is refused to writes but can be read,
since reading it is how an assistant answers why a package will not import or
a kernel will not start: the user's own Python packages
(`~/.local/lib/python*/site-packages` and PyPy's, which come ahead of the
system's), R's user library (`~/R/*-library`), IPython profiles
(`~/.ipython`), Jupyter's kernel specs (`~/.local/share/jupyter`), Julia's
`~/.julia/config`, a conda, mamba or miniforge install in home apart from
its `envs` and `pkgs`, any conda environment's `etc/conda/activate.d` and
`deactivate.d`, `.pth` files in any `site-packages` and `sitecustomize` or
`usercustomize` anywhere in home, the startup files of cargo, nvm, vim,
neovim, emacs, tmux, screen, Mercurial, curl and wget, module system, Spack,
mamba, matplotlib and code-server config, VS Code's tasks, launch
configurations, settings and workspace files, sandbox and shared apps in
`~/ondemand/dev` and `~/ondemand/share`, and the files the Dashboard acts on:
its session records and apps' `context.json`, everything in a Batch Connect
session's output directory, and a project's `.ondemand/job_log.yml` and its
launchers' `form.yml` and `cache.json`. A conda base under another name is
recognised by its `conda-meta` and `condabin` directories. An existing file
with more than one hard link in any conda install or environment, found by
a `conda-meta` directory above it, is refused to writes too, since conda
links package files into every install that uses them.
These are matched at their real
location too when `~/.local`, `~/R` or a conda install is a symlink, as it
often is to get around home quotas.

The list covers the common persistence and credential paths and is not
exhaustive. It is a backstop, not a boundary.

Writes are also refused in a directory everyone can write to without the
sticky bit. In a shared directory with the sticky bit, such as `/tmp`, a new
directory may be made but files go in a directory of the user's own, and in a
temp root another user's directory is refused. On Linux the directory is
judged again on the open directory when the write happens. What the app
creates under a temp root is created `0600` or `0700`. Nothing is served
when the home directory is empty, relative or missing.

If a denied name is itself a symlink, as when dotfiles are kept in a
repository and linked into place, the file or directory it points at is
denied too.

It is enforced against the requested path, its resolved form, and the
destination a symlink chain actually reaches — following the chain to its end
rather than one hop. Names are compared case-folded, because on macOS and
Windows filesystems `~/.SSH` and `~/.ssh` are the same directory. Hardlinks to
denied files are caught by device and inode, since a second name for a file
resolves to itself. A recursive delete is refused outright if a denied home path lies
anywhere in the tree. The rule for git is by name and shape, which cannot be complete: it covers
`.git` anywhere, a directory git would accept as a repository, and the entry
that would turn a directory into one, including the `commondir` form. A git
repository inside the tree is removed with it:
its internals are denied to writes because a hook is code that runs later,
and removing one leaves nothing to run.

The hard case is a path that does not exist yet: the kernel canonicalises
nothing, so every check runs on the caller's spelling. That is where each
bypass we have found has lived, and most of `test/handlers/files_test.rb` is
aimed at it — dangling symlinks, symlinked parent directories, multi-hop
chains, case variants, hardlink aliases, and traversal. Each of those tests was
written against a specific bypass and verified to fail without its fix.

Checking a path and then opening it resolves the path twice, and in a shared
directory such as `/tmp` another user can replace part of it with a symlink
in between. On Linux the app does not resolve twice. Each file operation
opens the parent directory, asks the kernel where that open directory is,
applies the rules above to that location, and then works on the entry by name
inside it, refusing a symlink that appears in the entry's place. Missing
parent directories are created the same way, one level at a time. Nothing is
created, written, truncated or deleted before the check. FIFOs and device
nodes are refused, since opening one can block a worker indefinitely.
`test/handlers/pinned_files_test.rb` runs these swaps, including a second
process flipping a symlink as fast as it can.

This depends on `/proc/self/fd`, which every Linux host normally has. If a
Linux host is missing it, the file operations are refused with an error that
says so; the app does not fall back to a weaker method. Each start logs which
method is in use (`op=file_access mode=pinned`). A recursive delete holds
each directory open as it descends and never follows a symlink. A listing
describes each entry itself, so a symlink is reported as a link and says
only the path written in the link, not anything about what is at that path.

On systems that never had `/proc/self/fd`, which means development on macOS,
the app checks the path before and after the open instead. That narrows the
window without closing it, and is not a deployment configuration.

**What is enabled.** A fresh install serves the read tools only. A site turns
on job submission (`jobs`) and file writes (`files_write`) as groups, removes
individual tools by name, and can switch the REST API or the MCP endpoint off
entirely or serve it the read tools only (`read_only`), so that only programs
on the portal host can make changes. A tool that is off is absent from the MCP tool list, not listed and
refused, and its REST route returns 403. Settings the app cannot understand
turn both surfaces off until they are fixed: an unknown group, tool or key, a
switch with a value it does not take, or a settings file that could not be
read. The reason is in the PUN log and at `/health`. Changes to the settings
file reach running PUNs within seconds, so a site can switch the app off
without restarting them. `test/capabilities_test.rb` covers each of these.

A site can also let another app in the portal start the MCP server as a
child process (`bin/mcp-stdio`, `local: true`, off by default). That path has
no application token and no cross-site check of its own: the caller is a
process already running as the user, and the tools reach the network only
through that program, such as ood-agent's chat page. That program's own
authentication and cross-site protections are the boundary, so turn `local`
on only for programs the site trusts with that. `read_only` on `rest` and `mcp`
does not limit this path: it separates ways of connecting, not programs, and
any program running as the user on the portal host can start the helper. The tool settings, the
request checks and the audit log are the same as for `/mcp`. The script
refuses to start, before it loads anything, as root or when its real and
effective user or group ids differ.
`test/mcp_stdio_test.rb` covers it. The switch governs what a
site-installed app is offered. It is not a barrier against the user, who
starts the process, sets its environment, and has a shell.

**Authentication.** Apache authenticates every request before it reaches the
PUN; the app trusts that and identifies the user from the OS, not from anything
in the request. Sites may additionally require a per-client application token
(`OOD_API_APP_TOKENS=true`). Only a SHA-256 digest of each token is stored, in a
`0600` file, and digests are compared in constant time, so a copy of the token
file does not yield a working token.

An application token is a per-client credential that can be revoked on its
own. It is not an independent second factor: anyone who holds the user's
session cookie or JWT can open the Dashboard and create one.

All REST requests, reads included, and all MCP requests are refused when the browser
reports another site as their source (`Origin` or `Sec-Fetch-Site`). REST writes
must also be `application/json`, which an HTML form cannot send. Clients that
are not browsers send neither header and are unaffected. A site that serves a
front end from another origin lists it in `OOD_API_ALLOWED_ORIGINS`.

The MCP endpoint is mounted as a sibling Rack app, outside the REST filters, so
it enforces the token itself — `lib/app_auth.rb` is the single point both
surfaces call. Tests in `test/api_test.rb` assert the two behave identically for
a missing, invalid, empty, or wrong-header token.

**Scheduler interaction.** A job's `output_path`, `error_path` and `workdir` are
validated exactly like any other write, because the scheduler creates those
files as the user. An output path is always supplied, and on Slurm an error
path too, so a `#SBATCH --output=` or `--error=` directive inside a submitted
script cannot redirect the scheduler's own output past that check. This
constrains where the scheduler writes, not what the script does when it runs.
A job with no `workdir` runs in the user's home, and a `workdir` or output
path in `/tmp` or another temp directory is refused, since the job runs on a
compute node with a `/tmp` of its own; so is such a path in
`options.native`. Job ids, job names, queue and
account names, dependency ids and the filename patterns in output paths are
held to fixed character sets before any scheduler command runs, and cancel,
hold and release act only on the user's own jobs. `get_job` reads the script
and output files only of the user's own jobs.

`options.native` — raw scheduler arguments — is **disabled** unless a site sets
`OOD_API_ALLOW_NATIVE=true`. It can express flags that override the paths this
app validates, and no amount of flag matching closes that reliably, so it is
opt-in rather than filtered. Everywhere else in Open OnDemand, `native` comes
from a site administrator's configuration rather than from a request.

A site that does opt in still gets path checking on the flags this app knows:
long and short forms, values given inline or as the next argument, values
bundled onto short flags, and abbreviated long flags, since schedulers accept
any unambiguous prefix and `--out=` means `--output=`. That is defence in
depth, not a guarantee — `native` is argv for whatever scheduler the site
runs, and a flag this app has never heard of can still name a path.

**Credentials in the environment.** The environment endpoint serves an allowlist
(scheduler and module prefixes, plus a fixed set of names), and a deny-pattern
refuses credential-shaped names within it — `SLURM_JWT` is a real Slurm variable
holding a bearer token and sits under an allowed prefix. The deny pass is a
backstop, not the primary control: if it ever fires, the allowlist is too wide,
and the app logs the name so an operator can narrow it.

**Audit trail.** Every operation on both surfaces is logged with the user, the
operation and the paths involved, including refused authentication attempts
and refused cross-site requests. When application tokens are on, each record
carries the id of the token that made the request. A job submission records the
SHA-256 digest and size of its script. Values are escaped so a caller-supplied
path cannot forge or split a record. Token values are never logged.

## What this app does not defend against

Stated plainly, because a control you believe in that does not exist is worse
than one you know is missing.

- **No rate limiting.** A looping client can saturate a shared scheduler.
  Apache fronts every request, so a request-rate module there covers the whole
  portal; scheduler-side limits such as `MaxJobCount` bound the damage.
- **Enablement is per site, not per user or per client.** A capability a site
  turns on is on for everyone who can log in, and for every client and token.
- **Secrets outside the deny-list are readable.** The list names a fixed set
  of paths. A credential kept anywhere else in an allowed directory can be
  read by an agent and end up in a model's context.
- **No per-user or per-group enablement.** As a `sys` app it is available to
  everyone who can log into the portal.
- **An application token is valid until its expiry or until it is revoked.**
  The default lifetime is 90 days and the site sets the maximum. A site can
  allow tokens that never expire; they are off by default.
- **Revoking a JWT at your IdP has no effect until it expires.** Apache
  validates it statelessly.
- **Recursive delete is a documented, valid call.** The deny-list protects the
  paths above and nothing else.

## What your deployment provides, not this app

Some protections come from the environment rather than from this code. If your
deployment differs from a stock OOD portal, re-check these.

- **`Host` validation.** When `servername` is set in `ood_portal.yml`, OOD's
  generated Apache config redirects any other host to it before the request
  reaches the PUN. With `servername` unset, which is the default, or with
  `server_aliases`, it does not. The app does not check `Host` itself. Every
  request still needs a credential for the portal, so a rebinding attack gains
  nothing, but set `servername` if you rely on this.
- **Authentication itself.** The app has no login. It trusts Apache entirely.
- **Job output paths, if you need a hard guarantee.** Slurm's `job_submit.lua`
  can rewrite `std_out` server-side and applies to every submission path, not
  only this one.

## Reporting a vulnerability

Please don't open a public issue. Report it through
[GitHub's private vulnerability reporting](https://github.com/Sweet-and-Fizzy/ood-api/security/advisories/new),
which keeps the report private until a fix is published.

Include the version or commit you tested, what you did, and what happened. A
reproduction against a running deployment is far more useful than a static
reading of the code — several findings in this project's history looked real in
source and were not, and several looked minor until exercised.

Fixes go to the latest release. There are no long-term support branches.
