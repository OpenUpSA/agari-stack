# Deploying AGARI v2 to staging

| URL | What |
| --- | --- |
| <https://agari-v2-staging.openup.org.za> | the SPA |
| <https://api-v2-staging.openup.org.za> | the API (`/admin/` is the Django admin) |
| <https://api-v2-staging.openup.org.za/info/health> | health and running version |
| <https://minio-v2-staging.openup.org.za> | object storage (used by presigned upload URLs) |

Mailpit and Elasticsearch have no ingress on purpose.

## What you need

* SSH to the controller. It has `kubectl`,
  `helm` and a checkout of this repo in `~/agari-stack`.
* For config changes only: the secrets file `agari-staging-v2-secrets.yaml`.

## Deploying

Every push to agari-platform `master` builds
`ghcr.io/openupsa/agari-platform:<short commit hash>`. The run summary of the
[image workflow](https://github.com/OpenUpSA/agari-platform/actions/workflows/image.yml)
shows the tag. To deploy it, run this on the controller

```sh
cd ~/agari-stack && git pull -q && helm dependency update charts/agari-stack >/dev/null
helm upgrade agari charts/agari-stack -n agari-staging-v2 \
  --reuse-values --set agari-platform.image.tag=<hash> --wait --timeout 15m
```

`--reuse-values` keeps every setting and secret from the last release, so only the
image changes. Migrations run before the new pods start, and `--wait` returns
once they are up. Check the result with:

```sh
curl -s https://api-v2-staging.openup.org.za/info/health
kubectl -n agari-staging-v2 get pods
```

To see which image is running, use `helm -n agari-staging-v2 get values agari | grep ' tag:'`.
A new frontend image works the same way, with `--set agari-frontend.image.tag=<tag>`.

The migrate Job runs `load_system` after `migrate`: it seeds the system
baseline — all seven pathogens, their submission schemas, and the isolate
search index — from the schemas shipped in the platform image. A fresh
install needs no seed step. Note this ties the image tag to the chart: an
upgrade that reuses a platform image older than `489ecad` (2026-12-02) fails
the migrate Job, because that image has no `load_system` command. After that
first bump, config-only upgrades are safe again.

### Seeding fixture data (optional)

Never part of the deploy path. To load the UAT fixture set — the acceptance
personas, fixture projects A–F plus Public, and isolates for all seven
pathogens (indexed into Elasticsearch inline):

```sh
kubectl -n agari-staging-v2 exec deploy/agari-platform-web -c web -- \
  python manage.py seed_uat_data --force
```

Idempotent; re-running repairs statuses, roles and isolate data back to the
fixture spec. The schemas ship in the image, so `--schemas-dir` is not
needed. `--force` is required outside `DEBUG` — by design: staging is not a
local fixture.

The support site (`agari-support`) ships with the same chart but is disabled in
`values/staging.yaml` until it has a published image. To turn it on: enable it
there, point `agari-support.image.*` at the pushed image and set
`agari-support.ingress.host` to the public hostname you want (e.g.
`support-v2-staging.openup.org.za`), and supply its SendGrid key as
`agari-support.secret.sendgridApiKey` **in the untracked secrets file** above —
never in `values/staging.yaml`. With no key set, requests are delivered via the
configured SMTP relay or only logged; `kubectl -n agari-staging-v2
logs deploy/agari-support` shows which mode is active.

### Changing config

Settings live in `values/staging.yaml` and the secrets file
Use this when either of them changes, or when a chart change needs new values

1. Edit `values/staging.yaml` and push it to master. Make sure its image tags
   match what's running (`helm -n agari-staging-v2 get values agari | grep ' tag:'`), or the upgrade will roll the
   image back.
2. Copy the secrets file to the controller, upgrade from both files, then delete
   the copy:

   ```sh
   scp agari-staging-v2-secrets.yaml ubuntu@k8s-controller.sanbi.ac.za:/tmp/
   ssh ubuntu@k8s-controller.sanbi.ac.za
   cd ~/agari-stack && git pull -q && helm dependency update charts/agari-stack >/dev/null
   helm upgrade agari charts/agari-stack -n agari-staging-v2 \
     -f values/staging.yaml -f /tmp/agari-staging-v2-secrets.yaml --wait --timeout 15m
   rm /tmp/agari-staging-v2-secrets.yaml
   ```

### Rolling back

```sh
helm -n agari-staging-v2 history agari
helm -n agari-staging-v2 rollback agari <REVISION> --wait
```

A rollback restores the previous image and config. It does **not** undo database
migrations. If a release contained a migration that the old code cannot run
against, roll forward with a fix instead.

## Adding users

* **Normal path:** sign in at the SPA with the email address. A magic link is
  mailed and the account is created on first sign-in. Then add the user to an
  organisation or project, as its owner in the app or in the Django admin.
* **Django admin:** <https://api-v2-staging.openup.org.za/admin/> as
  `admin@agari-v2-staging.openup.org.za`. There are no passwords: enter the
  address at `/admin/login/` and follow the emailed link. If mail is down,
  `kubectl -n agari-staging-v2 exec -it deploy/agari-platform-web -c web -- python manage.py sign_in_link <email>`
  prints a one-time link instead. Go to **Users → Add user**, then set name, surname and
  *accepted terms*.
