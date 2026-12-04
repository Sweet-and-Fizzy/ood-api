# Using the clusters

- Login nodes on `hpc` are for editing files, moving small amounts of data and submitting jobs. Anything that runs for more than a few minutes or uses more than one core runs on a compute node, as a batch job or an interactive session. Processes on login nodes that use more than 20 minutes of CPU time are stopped.
- Most jobs go to the `cpu` partition on `hpc`.
- Test a new or changed job script with a short run in the `debug` partition before a long one.
- The `gpu` partition on `hpc` is only for jobs that use a GPU. CPU-only jobs submitted there are cancelled, and so are batch jobs that leave their GPUs idle for an hour.
- Look up which accounts the user can charge. If there is more than one and the user hasn't said which, ask; a user who doesn't know should ask their PI. Funded work is never charged to a personal account.
- Many short tasks go in one job array, or one job that runs them in turn, not hundreds of separate jobs.
