# Job efficiency findings

When you ask about a finished Slurm job, the assistant can say what the job
used against what it asked for, and what to change next time. These notes are
called findings. They appear in `get_job` for one job, as a short note on each
job in `list_historic_jobs`, and as a ranked summary of the last few days in
`check_my_jobs` (`GET /api/v1/jobs/check` over REST). This page explains what they say, where the numbers come from,
and the settings a site can change.

Findings are only given for your own jobs, and only on Slurm clusters. Other
schedulers don't keep the figures. A job that belongs to someone else gets no
usage and no findings, and ood-api makes no accounting call for it.

## What a finding says

Each finding says in plain words what happened ("It used about 2 of the 16
cores it asked for"), gives the exact numbers, says what to do, and says where
the numbers came from and which thresholds were used. A finding is one of two
strengths. A strong finding is a failure or clear waste. A plain finding is
something that could be tuned. A job gets at most three findings, failures
first, then strong, then plain. The strength and the rule's name only order and
identify findings inside ood-api: the text the assistant reads leaves both out,
because a model given them turns them into headings such as "Out of Memory
(Strong)".

| Rule | Says | Strong | Plain |
|---|---|---|---|
| `out_of_memory` | The job ran out of memory | Always | |
| `out_of_time` | The job hit its time limit | Always | |
| `failed` | A batch job ended `FAILED` and ran out of neither memory nor time, giving its exit code | Always | |
| `did_not_run` | A node, or the whole job, did almost no work (not judged for GPU jobs) | CPU under 1%, or a node with no CPU time | |
| `cores_unused` | Fewer cores used than asked for | CPU efficiency under `cpu_strong` | Under `cpu_plain` |
| `gpu_unused` | GPUs held but not used | Any GPU at 0%, or at or under `gpu_strong` | At or under `gpu_plain` |
| `memory_unused` | Much less memory used than asked for | | Peak under `memory_plain` of the request |
| `time_unused` | Much less time used than the limit | Run time at or under `time_strong` of the limit | At or under `time_plain` |
| `idle_session` | An interactive session that sat idle | A GPU at or under `idle_session_gpu` for over `idle_session_hours` | Four or more cores asked for and about one used (1.05 cores or fewer) |

Out of memory is reported when Slurm recorded the state `OUT_OF_MEMORY` for the
job or a step, when a job that failed has a step Slurm stopped at or above its
memory request, or when the end of the job's error file has slurmstepd's own
out-of-memory message. A program's message such as "CUDA out of memory" doesn't
count, since that is about a GPU or the program's own limit. The next request
suggested is the larger of the old request times 1.5 and the peak times 2,
rounded up as below, and always above the request that died. When that is more
than one node on the partition can give, the finding says so and suggests a
partition with more memory per node. A per-CPU suggestion is never more than the
partition's `MaxMemPerCPU`. When the job needs more than that, the finding says
so and suggests more CPUs or a partition with more memory per CPU. When the job
already asked for that most per CPU, or for more than it, it is not told to ask
for the size that died: the finding gives the cap as the size and the CPU count
that would hold the memory needed at the cap, so the job's total memory still
grows.

A job that ends `TIMEOUT` is told it needs more time or the program could save checkpoints, up
to the partition's `MaxTime`. A job whose limit was already `MaxTime` is not
offered a longer one: the finding says it had the longest limit and suggests
checkpoints or a partition with a longer limit. When Slurm gives no `MaxTime`
(`UNLIMITED`, or the lookup fails) the advice is as without it.

A job can end `COMPLETED` even though one of its steps ran out of memory, as
when an `srun` step is killed and the script carries on. It still gets the
out-of-memory finding, with the same suggestion, but worded as advice for next
time: the finding says the script can be edited rather than that a resubmit is the next step, and the
job is not also told it could ask for less memory.

The failure findings come from any job. The rest are advice for next time, and
they come only from jobs that ended `COMPLETED`, so a job that was cancelled or
failed is never told to ask for less. They are also left out for a job that
ran under `min_run_seconds`, which is too short to judge. A job that did
essentially no work says nothing about what it needs, so it gets the
`did_not_run` finding but no suggestion of a smaller memory request or shorter
limit. A job that ran out of memory or time is not told to ask for less of
either. A resubmit is named as the next step only for jobs that ran out of
memory or time. For a completed job the
finding says the script can be edited, and no new tool is involved. The tool
descriptions tell the assistant to say in one sentence that it can do either,
and when the user agrees to call `submit_job` or the file tools, which show an
approval card. Findings are statements of fact, never instructions. In
`check_my_jobs`, a group whose most recent run completed with no failure is
past its out-of-memory or out-of-time failure: the item says what that latest
run completed with ("The latest run, at 1G, completed; the script should ask
for at least that") and says the script can be edited, not that a resubmit
is the next step. A group whose latest run failed keeps the resubmit sentence.

A batch job that ended `FAILED` for any other reason, most often its program's
own non-zero exit, gets the `failed` finding: its exit code, and that the end
of its output and error files usually says why. It suggests no change, since
the cause is in the job's own output. A job whose memory was killed never gets
it, even where `out_of_memory` is turned off. In `check_my_jobs` it is one of
the failures listed first. Once a later run of the same job completes, the item
says so and ranks with the advice for next time, since there is nothing left to
fix.

The cores a job "asked for" are the CPUs it requested, not what Slurm gave it.
When Slurm allocated more (hyperthreads, or a whole node), the finding says so
and judges only the request. GPU jobs get no CPU finding. A job is called a
serial program, and told that asking for 1 core should be enough, only when it
used about one core: 1.05 cores or fewer, which allows a little over the 0.85
to 1.01 of one core that Jobstats calls serial. A job that used more than that,
but still far fewer cores than it asked for, is told to check that the program
is set to use them all, and is given no smaller number of cores.

Suggestions are written the way the job asked: `--mem` (per node),
`--mem-per-cpu` or `--mem-per-gpu`, read from the job's submit line and then the
`#SBATCH` lines in its script. Never more than one, since sbatch takes only
one. When neither names a memory option (a script sbatch read from stdin, as
the Dashboard submits, can't be seen), the directive is unknown: the finding
gives both forms, such as `--mem=10G (or --mem-per-cpu=3G if the script asks
per CPU)`, with the per-CPU form only when the cores are known, says to
replace the script's existing memory line rather than add one, and never
suggests `--mem-per-gpu`; its evidence names no flag. A Slurm before 21.08
that records ReqMem with a `c` or `n` suffix names the directive that way. For
`--mem-per-gpu` the size is the per-node figure divided by the GPUs on each
node. When the GPU count wasn't recorded there is no size per GPU to give, so
the finding gives no memory suggestion, and its evidence still names
`--mem-per-gpu`. For `--mem-per-cpu` with Jobstats data, the peak is the
largest memory used per CPU over the nodes, so a one-CPU node using most of its
share is not averaged away by a big one; when any node has no CPU count
recorded, there is no per-CPU shrink suggestion. A memory suggestion is the peak
times 1.2 (the headroom Jobstats uses), then rounded up by ood-api to the next
100M up to 900M and to the next whole G above that. It is never below the peak,
and is only given when it is below what the job asked for. A time suggestion is
the run time times 1.2, rounded up to the next 15 minutes.

The wording says "unused", and makes no judgement about the person.

### Interactive sessions

A session started from the Dashboard (a job whose name begins with the portal
name and a slash, `ondemand/` unless `OOD_PORTAL` is set to something else, or
whose working directory is a `batch_connect/.../output/<uuid>` session
directory, or whose id is in the Dashboard's session records for that cluster)
sits idle much of the time by design and usually ends by running out of time.
So it is judged by different rules. It keeps the out-of-memory finding, and
gets only the `idle_session` rules: a GPU at or under `idle_session_gpu` percent
for more than `idle_session_hours` hours, which is strong, and a note when it
asked for four or more cores and used about one (1.05 cores or fewer), which
points at the session form's "Number of cores" field. It is never offered a
resubmit or a script edit. Sessions are left out of `check_my_jobs` unless the
assistant asks with `include_sessions`.

A shell from `salloc` or `srun --pty` is idle by design too, and has no script
to edit. Slurm records no batch step for such a job, so a job whose steps
include no batch step is judged as a session in the same way. A job with no
step rows at all is judged as a batch job.

## Where the numbers come from

If Jobstats is running on the cluster, it writes a summary of each job into
Slurm's AdminComment field, and ood-api reads that. Otherwise, or when the
summary is missing or doesn't parse, it uses Slurm accounting (`sacct`). Every
finding says which one: "Jobstats" or "Slurm accounting".

Jobstats measures each node, so its memory and GPU figures are for the whole
job. Accounting is coarser. Its memory figure is per step, and steps of one
job can run at the same time, so for a single-node job in which every step that
has a figure ran one task the job's peak is taken as the sum over those steps
(an upper bound, capped at the request, but never below the largest single
step, since a step above the request is what a memory kill looks like).
Otherwise the finding labels it "one task's peak" (a multi-node job, where the
figure is one task on one node) or "an estimate" (a step of several tasks,
where the figure is multiplied out and summed over steps), and the number is
never used to suggest asking for less. Accounting doesn't measure GPUs at all,
so a GPU finding needs Jobstats. A value Slurm didn't record is shown as "not
recorded", never as 0.

ood-api never reads Jobstats' `config.py` and never runs the `jobstats`
command. It reads the summary text in AdminComment and applies its own copy
of the thresholds, below. A site that changed its Jobstats thresholds should
set the same values in `config.yml`, or the two will disagree.

For an ordinary user's `sacct` to return AdminComment for their own jobs, the
cluster must allow it. This was confirmed on Slurm 22.05 with and without
`PrivateData=jobs,usage` in `slurmdbd.conf`. If a cluster hides it, findings
fall back to accounting figures.

## Settings

Everything is optional. With no settings, the thresholds are Jobstats' own and
every finding says so, as "(the defaults, from Jobstats)". Settings go in an
`efficiency` section of the app's `config.yml`, which takes effect within a
couple of seconds like the rest of that file, and a finding that uses a changed
value says "(this site's setting)" instead.

| Setting | Jobstats `config.py` name | Default | Meaning |
|---|---|---|---|
| `cpu_strong` | `CPU_UTIL_RED` | 65 | CPU efficiency under this is strong |
| `cpu_plain` | `CPU_UTIL_BLACK` | 80 | CPU efficiency under this is plain |
| `gpu_strong` | `GPU_UTIL_RED` | 15 | GPU use at or under this is strong |
| `gpu_plain` | `GPU_UTIL_BLACK` | 25 | GPU use at or under this is plain |
| `time_strong` | `TIME_EFFICIENCY_RED` | 10 | Share of the time limit used, at or under this is strong |
| `time_plain` | `TIME_EFFICIENCY_BLACK` | 60 | At or under this is plain |
| `memory_plain` | `MIN_MEMORY_USAGE` | 70 | Peak under this share of the request is plain |
| `min_run_seconds` | | 300 | Jobs shorter than this are not judged for efficiency (failures still are) |
| `memory_headroom` | | 1.2 | A memory suggestion is the peak times this (Jobstats uses 1.2) |
| `time_headroom` | | 1.2 | A time suggestion is the run time times this |
| `idle_session_gpu` | | 15 | A session's GPU use at or under this counts as idle |
| `idle_session_hours` | | 8 | Hours a session must run to be called idle |
| `check_core_hours` | | 10 | Unused core-hours that make a plain finding worth saying in `check_my_jobs` |
| `check_gpu_hours` | | 2 | The same for unused GPU-hours |
| `check_memory_gb_hours` | | 100 | The same for unused memory, in GB-hours |
| `check_repeat_jobs` | | 3 | Runs of one job with the same plain finding that make it worth saying |
| `check_max_jobs` | | 1000 | The most recent jobs `check_my_jobs` examines on a cluster, from 1 to 1000 |

The rounding ood-api applies to a memory suggestion happens after the 1.2
headroom, so a suggestion can be a little above 1.2 times the peak, and the
finding credits each part to its owner.

A setting can be given for the whole site, for one cluster, or for one
partition, and the most specific one wins. The same goes for `off`, a list of
rules to switch off, taken as a whole list from the most specific level that
names it. The rule names are `out_of_memory`, `memory_unused`, `cores_unused`,
`gpu_unused`, `out_of_time`, `failed`, `time_unused`, `did_not_run` and
`idle_session`.

```yaml
efficiency:
  cpu_strong: 60
  off: [time_unused]
  clusters:
    hpc:
      memory_plain: 50
      partitions:
        gpu:
          gpu_strong: 10
          off: []
```

A value of the wrong kind or out of range is logged in the PUN log and ignored,
and the next level's value, or the default, is used. Percentages go from 0 to
100, headrooms are at least 1, counts are whole numbers (`check_max_jobs` from 1 to 1000), and a strong
threshold may not be above its plain one. An `off` that is not a list is passed
over the same way. An unknown setting or rule name is logged and
ignored. A mistake here never turns off a tool, unlike a mistake in the rest of
`config.yml`.

## check_my_jobs

`check_my_jobs`, or `GET /api/v1/jobs/check` over REST, looks at your
finished jobs from the last `days` days (7 by default, up to 30), on one
cluster or on every Slurm cluster you can see, and reports the few things most
worth changing. Repeats of one job, meaning the
same name, partition and number of cores, are one item, so forty runs of the same
script are one thing to change. Failures come first, though at most three
failure groups are shown. A plain finding is said only when the unused resource
adds up over the runs (at least `check_core_hours`, `check_gpu_hours` or
`check_memory_gb_hours`) or it keeps happening (at least `check_repeat_jobs`
runs). A plain `time_unused` finding has no unused resource to add up, so it is
said only when it repeats. A strong finding is always said.

At most five items are shown, and no more than three of them failures, so unused
resources always get some room. Failures are ranked by the work lost and then
by how many runs failed. The rest are ranked by strength, then by what was left
unused, with the most recent first among equals, and a group whose only finding
is a shorter time limit comes last in its tier. The reply says how many more
groups were left out. A failure item whose latest run failed says which runs completed and at what
request, since that is the best guide to what the job needs. If a cluster has
more than `check_max_jobs` jobs in the window, the most recent are examined and
the reply says so.

The tool's reply ends with the jobs still queued or running on each cluster it
looked at, the list `list_jobs` gives, with why each waiting job is waiting and
when Slurm expects it to start. The REST answer leaves them out; `GET
/api/v1/jobs` lists them.

## What it costs the scheduler

Findings add Slurm calls, all made as the user. For up to 200 jobs examined,
two `sacct` calls: one for the jobs' own rows, and one with their steps, which
supplies CPU time that `sacct` leaves out of the first on Slurm 22.05. Slurm
is asked for 200 jobs at a time. `check_my_jobs` adds one `sacct` call per
cluster for the job list, and the tool one `squeue` call per cluster for the
jobs still to finish. A finding for a job that ran out of time or memory adds one
`scontrol show partition` call per answer for the partition limits. An
out-of-memory finding also adds one `sinfo` call per partition to learn the
memory of a node, only for partitions whose limits don't already give it; a
timeout never makes that call. `get_job` on a job that is still running or that isn't yours
makes none of these calls.
