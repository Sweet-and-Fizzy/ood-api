Read-only `sacct` output captured on the demo cluster (made-up names), with `|` as the delimiter. ood-api's own calls use the unit separator; the test helpers swap `|` for it.

- `demo_hpc_jobs.txt`: `sacct -j IDS -X -n -P --noconvert -o JobID,State,ReqMem,ReqCPUS,AllocCPUS,NNodes,Elapsed,Timelimit,ReqTRES,AllocTRES,Partition,User,JobName,AdminComment,WorkDir,SubmitLine`
- `demo_hpc_steps.txt`: `sacct -j IDS -n -P --noconvert -o JobID,State,NTasks,MaxRSS,TotalCPU` (job rows and step rows)
- `demo_hpc_recent_ids.txt`: `sacct -j IDS -X -n -P -o JobID,Submit`

Slurm 22.05.11. Job ids: 4300019, 4300021, 4300058, 4300060, 4300072, 4300073 to 4300076, 4300109, 4300111.
