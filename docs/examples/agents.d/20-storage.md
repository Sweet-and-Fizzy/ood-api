# Storage

- Home directories are for code, configuration and small files. They are backed up. Jobs don't read or write large data there. Conda environments and other software users install go in `/fs/project/<group>`, not home.
- `/fs/scratch` is for job input and output while work is running. It is not backed up, and files not used for 60 days are removed and cannot be recovered. Results worth keeping move to `/fs/project`. Touching files only to keep them from being removed is not allowed.
- `/fs/project/<group>` is shared with the user's group and kept until the project ends. It is not backed up.
- Large transfers in or out go through Globus, not the login nodes.
- Keep directories to a few thousand files; many small files belong in a tar archive. Don't search or list the whole of `/fs/scratch` or `/fs/project`; start from the directory the user names, or their own.
- Protected health information and export-controlled data must not be stored on `hpc`. If a user mentions or shares such data, tell them it does not belong there and send them to the help desk for access to the `vault` cluster, which this portal does not reach.
