Restoring & disaster recovery
=============================

Every repository this script writes — local and every target — is an ordinary restic repository. You never need this script to read your backups back; plain `restic` is enough.

Before you need this
--------------------

Do these now, while the machine works:

1. **Store every repository password and cloud credential off the machine**, e.g. in your password manager: the contents of `LOCAL_PASSWORD_FILE`, every `TARGET_*_PASSWORD_FILE`, and every `TARGET_*_ENV_FILE`. Without them, the offsite copy is unreadable — no one can recover it for you.
2. **Keep a copy of `/etc/restic-backup.env`** in the same place (it says where every repository lives).
3. **Test a restore** from an offsite target once — see "Test restore" below.

Common commands
---------------

Point restic at any repository with `-r` and its password file (S3 needs the credentials in the environment):

```bash
sudo -i                                     # restores of /home need root to keep ownership
export RESTIC_PASSWORD_FILE=/etc/restic/local.pass
R=/mnt/backup/restic-repo                   # or a target's REPO

restic -r "$R" snapshots                    # list snapshots
restic -r "$R" ls latest /home/alice/docs   # browse
restic -r "$R" find '*.pdf'                 # search all snapshots

# Restore one directory to a scratch location first, then move what you need:
restic -r "$R" restore latest --target /tmp/restore --include /home/alice/docs

# Or browse every snapshot as a filesystem (needs FUSE; Ctrl-C to unmount):
mkdir -p /mnt/restic && restic -r "$R" mount /mnt/restic
```

For an S3 / B2 target:

```bash
set -a; source /etc/restic/offsite-credentials.env; set +a
restic -r s3:s3.us-east-005.backblazeb2.com/your-bucket --password-file /etc/restic/offsite.pass snapshots
```

`restic restore` keeps ownership, permissions, timestamps, ACLs and extended attributes when run as root.

Rebuilding a dead machine
-------------------------

Use whichever copy survived: the local disk if only the OS died, otherwise a NAS/peer target, otherwise the cloud copy.

1. **Install the OS and restic ≥ 0.17** (see "Installing restic" in [README.md](README.md)).
2. **Recreate the secrets** from your password manager:
   ```bash
   sudo install -d -m 700 /etc/restic
   sudo nano /etc/restic/local.pass            # and every other .pass / .env file
   sudo chmod 600 /etc/restic/*
   ```
3. **Reach the repository.** Remount the backup disk, or mount the NAS share, or export the S3 credentials (see above). Then confirm restic opens it:
   ```bash
   sudo restic -r <REPO> --password-file /etc/restic/<file>.pass snapshots
   ```
4. **Restore.** Into place, as root:
   ```bash
   sudo restic -r <REPO> --password-file /etc/restic/<file>.pass restore latest --target /
   ```
   `--target /` writes files back to their original paths and overwrites what's there. For a partial or cautious restore, use `--target /tmp/restore` plus `--include`. Add `--host <oldhostname>` if the repository holds several machines.
5. **Reinstall the backup job:**
   ```bash
   git clone https://github.com/upmcplanetracker/multi-target-restic-backup.git
   cd multi-target-restic-backup
   sudo install -m 600 /path/to/saved/restic-backup.env /etc/restic-backup.env
   sudo sed -i 's/\r$//' /etc/restic-backup.env /etc/restic/*.env   # if they passed through Windows
   sudo ./install.sh --time 03:00
   sudo restic-backup.sh --validate
   ```
   If the new machine has a **different hostname**, set `RESTIC_HOST` in the config to the old one first: copies and retention only touch snapshots of `RESTIC_HOST`, so otherwise the old history is never pruned (the run warns about this).

   If the local repository was lost but a target survived, `--validate` reports the local repo as missing and the next run creates a fresh one. (On the *same* machine, first delete the repo's line from `/var/lib/restic-backup/known-repos`: a repository that vanished is otherwise never replaced silently.) Its snapshots then flow to the targets as usual; the targets keep their history. A repository directory that exists but has no restic `config` (e.g. a half-copied repo) is never initialized over — clear it or point `LOCAL_REPO` elsewhere.
6. **Run once and enable the timer:**
   ```bash
   sudo systemctl start restic-backup.service && sudo tail -n 40 /var/log/restic-backup.log
   sudo systemctl enable --now restic-backup.timer
   ```

### Seeding the local repo from a target (optional)

If you'd rather the new local repository start with the old history (instead of only new snapshots), copy it back from the target before the first run:

```bash
sudo restic -r /mnt/backup/restic-repo --password-file /etc/restic/local.pass init \
    --from-repo <TARGET_REPO> --from-password-file /etc/restic/<target>.pass --copy-chunker-params
sudo restic -r /mnt/backup/restic-repo --password-file /etc/restic/local.pass copy \
    --from-repo <TARGET_REPO> --from-password-file /etc/restic/<target>.pass
```

Test restore
------------

Do this from your *offsite* target occasionally, ideally from a different machine — it's the only way to know the passwords you saved actually work:

```bash
restic -r <OFFSITE_REPO> --password-file <saved password> restore latest \
    --target /tmp/restore-test --include /home/alice/some/important/dir
ls -la /tmp/restore-test/home/alice/some/important/dir && rm -rf /tmp/restore-test
```

Restic can also verify stored data without restoring: `restic -r <REPO> check --read-data-subset 5%` (downloads and checks about 5% of the data — mind S3 egress costs).
