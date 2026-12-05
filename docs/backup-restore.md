# PVC Backups and Restore (VolSync + restic → Backblaze B2)

Nightly, incremental, client-side encrypted backups of the Longhorn PVCs to a Backblaze B2 bucket.

## How it works

| Piece | Where |
| --- | --- |
| VolSync operator | `k8s/apps/volsync.yaml`, `k8s/charts/volsync/` (namespace `volsync-system`) |
| VolumeSnapshot CRDs (required by the VolSync operator, no snapshot-controller) | `k8s/apps/snapshot-crds.yaml` |
| What gets backed up, schedule, retention | `k8s/charts/backups/values.yaml` |
| B2 key and restic password (SOPS) | `k8s/charts/backups/secrets.yaml` |
| restic cache StorageClass (1 replica) | `k8s/charts/longhorn/templates/storageclass-cache.yaml` |
| Health check (`backups` app turns Degraded on failure) | `k8s/charts/argocd/values.yaml` → `configs.cm` |
| Backrest web UI | `k8s/charts/backups/templates/backrest.yaml` |

- One `ReplicationSource` per PVC, in the PVC's namespace. Each one has its own restic repo: `s3:https://s3.eu-central-003.backblazeb2.com/woohp-backups/<namespace>/<pvc>`.
- `copyMethod: Clone`: VolSync clones the PVC (Longhorn CSI clone), backs up the clone, then deletes it. The app keeps running.
- Schedule: 04:00 UTC (05:00 Paris in winter, 06:00 in summer), staggered 2 min per PVC. The VolSync image ships no tzdata, so `CRON_TZ=Europe/Paris` fails with `unknown time zone`. Postgres dumps run at 04:30 Europe/Paris (CronJob `timeZone`), i.e. 03:30 UTC in winter and 02:30 UTC in summer, always before the backups. Keep the dumps before `schedule.hour` in both seasons, or the dumps PVCs get backed up with the previous day's dump.
- Retention: 7 daily, 4 weekly, 6 monthly (restic `forget`), pruned every 7 days.
- Postgres (CNPG): a `<cluster>-dump` CronJob writes `pg_dump -Fc` to the `<cluster>-dumps` PVC, which is backed up like any other PVC. The CNPG PGDATA PVCs are **not** backed up.
- Not backed up: the NFS media library (`media-data`), paperless `consume`/`export`, etcd/Talos (rebuilt from git).

## Break-glass items (1Password)

All of these must exist outside the cluster. Without them, nothing can be restored after losing the cluster and the laptop.

| Item | Source |
| --- | --- |
| SOPS age private key | `~/.config/sops/age/keys.txt` |
| restic repo password | generated in 1Password, copied into `k8s/charts/backups/secrets.yaml` |
| B2 keyID and applicationKey | B2 UI (shown only once, at creation) |

## One-time setup

1. B2 UI, Buckets → Create: private bucket `woohp-backups`, region EU Central.
2. Bucket → Lifecycle Settings → **Keep only the last version of the file**. Without it, files pruned by restic stay as hidden versions and are still billed.
3. Application Keys → Add: restricted to `woohp-backups`, **Read and Write** (restic prune needs delete). Store keyID + applicationKey in 1Password right away.
4. Generate the restic password in the same 1Password item.
5. Create the encrypted values file (the `.sops.yaml` rule encrypts it):

   ```bash
   cd k8s && sops charts/backups/secrets.yaml   # sops looks for .sops.yaml from the current directory (k8s/.sops.yaml)
   ```

   ```yaml
   b2KeyId: <keyID>
   b2AppKey: <applicationKey>
   resticPassword: <restic password>
   ```

## Check backup status

```bash
kubectl get replicationsource -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,LAST:.status.lastSyncTime,NEXT:.status.nextSyncTime,RESULT:.status.latestMoverStatus.result
kubectl get cronjob -A | grep -- -dump   # pg_dump CronJobs
```

The `backups` ArgoCD app (and the Glance argocd-apps widget) shows `Degraded` when a backup failed and `Progressing` before the first run. Mover logs: `kubectl -n <ns> get replicationsource <pvc> -o jsonpath='{.status.latestMoverStatus.logs}'`.

## Add a PVC

1. Find the file owner in the running pod: `kubectl -n <ns> exec deploy/<app> -- stat -c '%u %g' <mountPath>`.
2. Add `- { namespace: <ns>, pvc: <pvc>, uid: <u>, gid: <g> }` to `volumes` in `k8s/charts/backups/values.yaml`. Omit `uid`/`gid` for root-owned data.
3. For a CNPG database, add `- { namespace: <ns>, cluster: <cluster> }` to `databases` instead.

## Run a backup now

Set `manualTrigger` in `k8s/charts/backups/values.yaml` to a new value (e.g. `2026-12-04-a`) and push. Every PVC is backed up once. Set it back to `""` afterwards to return to the schedule.

## Backrest UI (browse snapshots, grab a file)

`https://backrest.raccoon-pence.ts.net` (tailnet only), user `thomas`, password in 1Password. Deployed by the `backups` chart (`templates/backrest.yaml`, namespace `backrest`).

- **Read-mostly.** VolSync stays the only writer: no Backrest plans, prune disabled, `autoUnlock: false`. Backrest only lists and browses snapshots, restores files, and runs `restic check` on the 1st of each month at 14:00 (reads 5% of the data, free under B2's 3x egress allowance).
- **Config comes from git.** `config.json` is rendered from the `volumes`/`databases` lists and secrets, then copied into the pod at each start. A PVC added to the backups shows up in Backrest automatically. Changes made in the UI are lost at the next restart.
- `autoInitialize: true` is required because Backrest needs each repo's id (`guid`). On an existing repo it only reads it. On a repo VolSync has not created yet, it runs `restic init` with the same password, and VolSync reuses that repo.
- Change the password: run `htpasswd -nBC 10 thomas | cut -d: -f2 | tr -d '\n' | base64` and put the result in `backrestPasswordBcrypt` (`cd k8s && sops charts/backups/secrets.yaml`).
- A Backrest operation holds a restic lock. If VolSync's weekly prune hits it, VolSync fails with `repository is already locked` (`backups` turns Degraded) and retries at the next run.

## Restore a PVC in place

ArgoCD self-heal would scale the app back up, so pause auto-sync first. The root app re-applies the child Application specs, so pause it too.

```bash
NS=<ns>; PVC=<pvc>; APP=<argocd app>
kubectl -n argocd patch application app-of-apps --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl -n argocd patch application $APP --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl -n $NS scale deploy/$APP --replicas=0
kubectl -n $NS get replicationsource $PVC -o jsonpath='{.spec.restic.moverSecurityContext}'   # copy into the RD below
```

```yaml
apiVersion: volsync.backube/v1alpha1
kind: ReplicationDestination
metadata:
  name: restore-<pvc>
  namespace: <ns>
spec:
  trigger:
    manual: restore-once
  restic:
    repository: restic-<pvc>
    destinationPVC: <pvc>
    copyMethod: Direct
    enableFileDeletion: true   # make the PVC match the snapshot exactly
    # previous: 1                              # 1 = the snapshot before the latest
    # restoreAsOf: "2026-12-01T00:00:00+01:00" # latest snapshot before this date
    # moverSecurityContext: <same as the ReplicationSource>
```

```bash
kubectl -n $NS get replicationdestination restore-$PVC -w -o jsonpath='{.status.latestMoverStatus.result}{"\n"}'   # wait for Successful
kubectl -n $NS delete replicationdestination restore-$PVC
kubectl -n argocd patch application app-of-apps --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
```

Re-enabling the root app restores the child app's auto-sync, and self-heal scales the deployment back up.

## Restore a Postgres database

1. Restore the `<cluster>-dumps` PVC as above (scale the app down, not the CNPG cluster).
2. Load the dump into the running CNPG cluster:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: <cluster>-restore
  namespace: <ns>
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26 }
      containers:
        - name: pg-restore
          image: ghcr.io/cloudnative-pg/postgresql:18   # same as pgDump.image
          command: ["/bin/sh", "-c", 'pg_restore --clean --if-exists --no-owner -d "$DB_URI" /dumps/<cluster>.dump']
          env:
            - name: DB_URI
              valueFrom: { secretKeyRef: { name: <cluster>-app, key: uri } }
          volumeMounts: [{ name: dumps, mountPath: /dumps }]
      volumes:
        - name: dumps
          persistentVolumeClaim: { claimName: <cluster>-dumps }
```

3. Delete the Job and re-enable auto-sync.

## Restore test into a new PVC

Create a PVC `<pvc>-restore-test` with the same size, then apply the ReplicationDestination above with `destinationPVC: <pvc>-restore-test` (no scale-down needed). Compare checksums:

```bash
kubectl -n $NS exec deploy/$APP -- sh -c 'cd <mountPath> && find . -type f -exec sha256sum {} + | sort -k2' > /tmp/src.sum
# debug pod mounting <pvc>-restore-test at /restore:
kubectl -n $NS exec restore-check -- sh -c 'cd /restore && find . -type f -exec sha256sum {} + | sort -k2' > /tmp/dst.sum
diff /tmp/src.sum /tmp/dst.sum && echo IDENTICAL
```

Files written by the app after the backup show up as differences. Run the test right after a backup.

## Full cluster rebuild

1. Rebuild with `docs/k8s-bootstrap.md`. ArgoCD recreates every app with **empty** PVCs, and VolSync, with the same restic repos (secrets come from git).
2. For each app in the `volumes` list: restore in place (above). Databases: restore the dumps PVC, then run the pg_restore Job.
3. About 5 min per app, ~1h30 in total.

## Break-glass restore from a laptop

No cluster needed, only restic and the 1Password items:

```bash
export RESTIC_REPOSITORY=s3:https://s3.eu-central-003.backblazeb2.com/woohp-backups/<ns>/<pvc>
export RESTIC_PASSWORD=...          # 1Password
export AWS_ACCESS_KEY_ID=...        # B2 keyID
export AWS_SECRET_ACCESS_KEY=...    # B2 applicationKey
restic snapshots
restic restore latest --target ./restore   # files land under ./restore/data/
```

## Troubleshooting

- **`permission denied` in mover logs**: the mover runs with the entry's `uid`/`gid`. Check the owner with `stat` (see "Add a PVC") and fix the entry.
- **`backups` app Degraded with `unknown time zone`**: a `CRON_TZ=` prefix came back into the schedule. Keep VolSync schedules in UTC.
- **A dumps PVC shows `Directory is empty skipping backup`**: the pg_dump CronJob has not written a dump yet. VolSync still reports `Successful`, so check the CronJob.
- **B2 storage keeps growing**: check the bucket lifecycle rule "Keep only the last version".
