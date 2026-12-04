# Writing site context

The Markdown files in `/etc/ood/config/agents.d/` tell every assistant that
uses ood-api how your site works. ood-api serves them as the `ood://context`
resource and from `GET /api/v1/context`. ood-agent reads them at the start of
every turn and adds them to the model's instructions, so the model has them in
front of it whenever it acts.

They are guidance, not limits. A well-behaved assistant follows them, but
nothing enforces them. What an assistant can actually do is set by ood-api's
[capabilities](installation.md#what-to-enable) and, in ood-agent, by the
confirmation card the user approves before anything changes.

[`examples/agents.d/`](examples/agents.d/) has the files for a made-up site,
Example University, to show the result.

## What to write

Write what your users would learn from the user guide, the help desk or a
colleague, and that no tool can look up: what each place and partition is
*for*, and the rules that go with it. In rough order of how much harm an
assistant does without them:

- **Login nodes.** What may run there and what happens to anything heavier.
- **Where data goes.** The purpose of each filesystem, which ones are backed
  up, which are purged and after how long, and where results should end up.
- **Restricted data.** Which kinds of data may not be stored on these
  clusters, and where they go instead.
- **Accounts.** How a user with several allocations chooses one, and anything
  that costs more than it seems, such as a partition that bills whole nodes.
- **Testing.** The partition or session to use for a short test before a long
  run.
- **Fair use.** Rules about idle GPUs, over-requesting, many tiny jobs, and
  very large numbers of files in one directory.
- **Moving and installing.** Where large transfers go, such as data transfer
  nodes or Globus, and where users should install their own software and
  environments.
- **Help.** Where to send a user, and that an assistant never asks for a
  password, key or token.

Name the cluster in each rule when the portal reaches more than one. Policies
are usually per cluster, and a rule that names none reads as true of all of
them.

Write each rule so the model can act on it in the conversation it is having.
"Look up the user's accounts, and ask which to charge when there is more than
one" can be followed; "charge the right project" cannot, because the model has
no way to know which project a piece of work is for.

Say what is normal as well as what is not. A rule about what the `gpu`
partition is for, with nothing about where ordinary jobs go, leaves the model
to guess a partition name when it suggests an alternative.

## What to leave out

- **Anything a tool reads live.** Partition limits, node counts and the
  software list come from the scheduler and the site's files each time they
  are asked for, and so do quotas and balances where the portal shows them. A
  number copied into a context file goes stale without anyone noticing, and
  the assistant then has two answers. Give a number only when no tool can
  read it, such as how long scratch keeps files, and check it when the policy
  changes.
- **Dated notices.** Outages and maintenance windows belong in the portal's
  announcements, which you remove when they pass.
- **Rules that need enforcing.** If something must not happen, switch it off
  in ood-api's settings rather than asking the model not to do it. To keep an
  assistant from cancelling jobs, `disable: [cancel_job]` removes the tool. A
  fresh install changes nothing until you turn on the `jobs` or `files_write`
  capabilities.
- **General advice.** How Slurm or Linux works is something the model already
  knows. Spend the space on what is particular to your site.

## Length and order

ood-agent uses the first 32 KiB of the joined files and leaves out the rest,
so the highest-numbered file is the one cut first. Keep the whole directory
well under that, and put the rules that matter most in the lowest-numbered
files. Every word is sent with every turn, and the model follows a short list
more reliably than a long one: the example site's three files are about 2 KB.

## Files and permissions

Only files ending in `.md` are read, in name order, and joined with each
file's name marked, so you can see which file a rule came from. Splitting
rules by topic, such as `10-usage.md`, `20-storage.md` and `30-help.md`, lets
different people own different files.

ood-api reads these files as the user whose assistant asked, and every user's
assistant reads them, so:

- the directory must be readable and searchable by everyone, and each file
  readable by everyone;
- the directory and every file must be owned by root and writable by neither
  group nor others. A file that is not is replaced with a note saying it was
  left out, and the log says why.

## Templates

Copy these into `/etc/ood/config/agents.d/` and replace every `<...>`. Delete a
line that does not apply rather than leaving it vague.

`10-usage.md`:

```markdown
# Using the clusters

- Login nodes on `<cluster>` are for editing files, moving small amounts of data and submitting jobs. Anything that runs for more than <a few minutes> or uses more than one core runs on a compute node, as a batch job or an interactive session. <What happens to heavier processes on login nodes.>
- Most jobs go to the `<general partition>` partition on `<cluster>`.
- Test a new or changed job script with a short run in the `<test partition>` partition before a long one.
- The `<partition>` partition on `<cluster>` is only for <purpose>. <What happens to jobs that don't belong there.>
- Look up which accounts the user can charge. If there is more than one and the user hasn't said which, ask. <Anything else about choosing, such as who to ask when they don't know.>
- Many short tasks go in one job array, or one job that runs them in turn, not hundreds of separate jobs.
```

`20-storage.md`:

```markdown
# Storage

- Home directories are for code, configuration and small files. They are <backed up / not backed up>. Jobs don't read or write large data there. <Where users install their own software and environments.>
- `<scratch path>` is for job input and output while work is running. Files not used for <N> days are removed and cannot be recovered. Results worth keeping move to `<project path>`.
- `<project path>` is shared with the user's group. It is <backed up / not backed up>.
- Large transfers in or out go through <data transfer nodes or Globus>, not the login nodes.
- Keep directories to a few thousand files. Don't search or list the whole of `<shared filesystem>`; start from the directory the user names, or their own.
- <Kinds of restricted data> must not be stored on `<cluster>`. If a user mentions or shares such data, tell them it does not belong there and <where it goes instead>.
```

`30-help.md`:

```markdown
# Getting help

- Problems with the clusters, accounts or allocations go to <help desk address>.
- Never ask a user for a password, key or token.
```

## Checking what an assistant sees

`GET /api/v1/context` returns the joined files, with each file's name marked,
before ood-agent's 32 KiB cut. It needs the REST API turned on. Without it, ask
the assistant "What are this site's rules?", and check that the rules from
your last file are there.
