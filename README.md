# Vayalorum: counter app + admin app

* `index.html` staff counter (phone) · `admin/index.html` admin website
* `supabase/schema.sql` database (already installed in the project "Staff desk") · `scripts/nightly.mjs` 12:30 AM Google Sheet backup
* `.github/workflows/deploy.yml` publishes both apps · `nightly-backup.yml` runs the backup

## Security design (what is, and is not, on the front end)
* The apps contain only the **anon public key**. It is meant to be public and can do nothing by itself: every table is locked (no direct access), and every action goes through a function that checks a staff or admin login token.
* Passwords are stored hashed (bcrypt). Logins lock for 10 minutes after 5 wrong tries. Sessions expire after 14 hours. Prices are calculated by the database, never trusted from a phone.
* The **master (service_role) key is not used anywhere** and must never be put in the apps or in GitHub. The nightly backup uses `BACKUP_SECRET`, which can only read a finished day and mark it copied; it cannot change or delete anything.
* If BACKUP_SECRET ever leaks, replace it: run `select public.set_backup_secret('NEW-LONG-RANDOM-VALUE');` in the Supabase SQL editor and update the GitHub secret.

## Setup
1. **Admin account** (once, in Supabase → SQL Editor, with your own password, 8+ characters):
   `select public.bootstrap_admin('admin','Owner','YOUR-PASSWORD');`
2. **GitHub**: private repo, upload this folder. Settings → Pages → Source: *GitHub Actions*. Settings → Secrets and variables → Actions:
   * **Variables**: `SUPABASE_URL` = `https://gecjwuaarsjstreuampj.supabase.co` and `SUPABASE_ANON_KEY` = the project's anon key (Supabase → Project Settings → API Keys, the "anon" legacy key that starts with `eyJ`)
   * **Secrets**: `BACKUP_SECRET`, `GOOGLE_SERVICE_ACCOUNT`, `GOOGLE_SHEET_ID`
   Push to `main`. Staff app: `https://<you>.github.io/<repo>/` · Admin: `.../admin/`
3. **Google Sheet**: Google Cloud Console → new project → enable *Google Sheets API* → IAM → Service accounts → create → Keys → add JSON key. Paste the whole JSON into the `GOOGLE_SERVICE_ACCOUNT` secret. Open the backup Sheet → Share → add the service account's `client_email` as **Editor**. `GOOGLE_SHEET_ID` is the text in the Sheet link between `/d/` and `/edit`.
4. Test: Actions → *Nightly Google Sheet backup* → Run workflow.
5. Sign in to `/admin/`, add staff in the Staff tab.

## How it behaves
* **No signal**: bills save on the phone and upload by themselves. Nothing stops.
* **Any real error** stops everything for staff and admin until the admin presses *Resume*. The error is in Admin → Logs.
* **Backup**: every night all of yesterday is copied to the Sheet. Admin → Archive → *Approve clearance* frees database space. Bills with money pending are never deleted.
* If the nightly backup fails, GitHub emails you and Admin → Logs shows `sheet_copy_failed`. Billing keeps running (set `HALT_ON_FAIL: "true"` in the workflow to stop billing instead).
