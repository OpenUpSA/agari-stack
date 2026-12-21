# AGARI demo on dokku10

A temporary AGARI for the project demo and sign-off, on a Dokku server instead
of Kubernetes. It runs the same published images as production. Nothing here
changes the charts.

| App | What | Public |
| --- | --- | --- |
| `agari-demo` | Frontend | https://agari-demo.openup.org.za |
| `agari-demo-api` | Platform API and worker | https://agari-demo-api.openup.org.za |
| `agari-demo-files` | MinIO (file downloads) | https://agari-demo-files.openup.org.za |
| `agari-demo-mail` | Mailpit (sign-in emails), password protected | https://agari-demo-mail.openup.org.za |
| `agari-demo-search` | Elasticsearch | no |
| `agari-demo-db` | PostgreSQL (Dokku service) | no |

`demo.conf` holds the host names and image tags. Passwords are generated on the
first deploy and kept only in Dokku's app config.

## Before the first deploy

1. Add A records for the four public names, all to `13.244.253.124`. The deploy
   works without them, but browsers cannot use the demo until they exist and
   `./demo.sh https` has fetched the certificates.
2. Create a GitHub **classic** token with only the `read:packages` scope, from an
   account that can read OpenUpSA's packages. Save it to a file, then:

   ```sh
   ./demo.sh registry-login <github user> < token-file
   ```

   This signs in Dokku as a whole, not just the demo. Delete the file afterwards.
3. `./demo.sh check`

## Deploy

```sh
DRY_RUN=1 ./demo.sh deploy   # print the commands only
./demo.sh deploy
./demo.sh seed
./demo.sh verify
./demo.sh info               # URLs and the Mailpit login
```

If a deploy stops half way, fix the cause and run it again: every step can be
repeated. `./demo.sh deploy api` updates one app.

## Signing in

There are no passwords. On the demo site, enter a seeded address such as
`te-owner@agari.localhost`, then open the link that arrives in Mailpit.
`./demo.sh link te-owner@agari.localhost` prints a link instead, valid for 60
minutes and usable once. Add `admin` for the Django admin:
`./demo.sh link admin@agari.localhost admin`.

| Account | Role |
| --- | --- |
| `te-owner` | Organisation owner |
| `te-orga` / `te-orgc` / `te-orgv` | Organisation admin / contributor / viewer |
| `te-padm` | Admin of Project A |
| `te-c1` | Contributor on Projects A to F |
| `te-view` | Viewer on Projects A to F |

Mail to real addresses also lands in Mailpit, unless the API is deployed with a
SendGrid key: `SENDGRID_API_KEY=... ./demo.sh deploy api`.

## Differences from the cluster

- No scheduled maintenance or reconcile jobs. If a submission sticks in
  "validating" after a restart:
  `sudo docker exec agari-demo-api.web.1 python manage.py recover_submissions`
- No backups. Treat all demo data as disposable.
- Uploaded files are capped at 2 GiB in total.
- Mailpit forgets its messages when it restarts.

## Afterwards

`./demo.sh destroy` deletes the apps and all demo data. Then sign Dokku out of
ghcr.io, revoke the token, remove the DNS records, and resize dokku10 back to
t3.medium.
