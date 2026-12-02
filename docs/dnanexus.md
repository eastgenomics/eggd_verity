# Running Verity on DNAnexus

This guide covers a first-time checkout and the recurring workflow for running
Verity as the `eggd_verity` DNAnexus HTTP app. The scripts expect the applet to
take `image` and `data` archive inputs.

## First-Time Setup

### Requirements

- Python 3.12 and Git.
- DNAnexus `dx` CLI, installed and authenticated with access to the dev project.
- `jq` and the standard `tar`, `stat`, and `bash` commands.
- Access to the `eggd_verity` applet and a verified `verity_db*.tar.gz` archive
  in the project. The Docker image archive is also required to launch the app.

Install the DNAnexus CLI using the [DNAnexus Toolkit installation
instructions](https://documentation.dnanexus.com/downloads). On Ubuntu or
Debian, install `jq` with:

```bash
sudo apt-get update
sudo apt-get install jq
```

### Clone and install Verity

Clone the `dev` branch and create the project virtual environment:

```bash
git clone --branch dev https://github.com/eastgenomics/eggd_verity.git
cd eggd_verity
python3.12 -m venv .venv
source .venv/bin/activate
python -m pip install --upgrade pip
python -m pip install -r requirements.txt
```

The repository includes `dxpy` for Python ETL access; the `dx` command-line
client is installed separately using the Toolkit instructions above.

### Authenticate

Log the CLI in, then create a local, ignored `.env` file in the repository root
with an API token for the pipeline:

```text
DX_TOKEN=<DNAnexus API token>
```

The CLI login and `DX_TOKEN` serve separate clients: the shell scripts use the
CLI login, while the ETL pipeline uses `DX_TOKEN`. Keep the token private and do
not commit `.env`.

```bash
dx login
```

Both scripts default to the dev project below. You can pass `-p project-...`
when using a different project; each script selects the chosen project itself.

```text
project-GjQJ6gQ4JKFyzkYgvFj7kvj6
```

The applet and image archive are expected in the project root. Database
archives may be kept in the root or a subfolder. If the project changes, update
`DEV_PROJECT` near the top of each script or pass `-p`.

## Updating the database: `scripts/update_verity_db.sh`

Run the updater from the repository root with the virtual environment active:

```bash
scripts/update_verity_db.sh
scripts/update_verity_db.sh -a "-30d"
scripts/update_verity_db.sh --path /verity_db
scripts/update_verity_db.sh --path /verity_db --force
```

Each run starts from the newest closed `verity_db*.tar.gz` archive in the
selected project folder. This is important for first-time clones: the updater
downloads the shared database before ETL, rather than silently starting with a
new local database. It validates that the archive contains a non-empty,
top-level `verity_db.sqlite3`, checks SQLite integrity, applies Alembic
migrations, runs the pipeline, and uploads a new archive to the same folder.

Before replacing an existing local database, the updater compares file sizes
and timestamps. It stops if the downloaded database is smaller than the local
one or the local database timestamp is newer than the selected DNAnexus
archive. Review the project archives before overriding that warning. Use
`--force` only when you have confirmed the chosen archive is the intended
baseline; it does not bypass archive or SQLite integrity checks. An existing
local database is copied to a timestamped `*.backup.YYYYMMDD_HHMMSS` file before
replacement.

These checks do **not** prove that the database contains the full pipeline
history. A valid archive can still contain only partial or recent data, and a
larger file is not necessarily more complete. This is especially important on
a first clone, where there is no local database for comparison. Confirm that
the selected archive is the intended complete baseline. Periodically remove
obsolete or known-invalid database archives from the project, while retaining
at least one verified archive; the updater selects by archive creation time and
will not automatically fall back if the newest archive is invalid.

If the pipeline finds archived MultiQC files, it requests unarchival and exits
without loading those files. The updater may still upload the resulting
database, so rerun it after the files are live and verify the resulting
baseline.

| Option | Default | Meaning |
|---|---|---|
| `-p PROJECT` | dev project | Project containing the applet and database archives |
| `-a CREATED_AFTER` | `-2w` | Passed to the pipeline as `--created_after` |
| `--path FOLDER` | `/` | Folder searched for the source archive and used for upload |
| `--force` | off | Override smaller/newer-local regression warnings |

The SQLite file defaults to `data/verity_db.sqlite3`. Set `VERITY_DB_PATH` in
the shell environment to use another file. Set `PYTHON=/path/to/python` to use
a different interpreter. This updater is for SQLite; it does not support a
`VERITY_DATABASE_URL` PostgreSQL database.

Stop any local Verity app or other process using this SQLite file before
refreshing it. Do not run multiple updater or ETL processes against the same
database at once.

If a replacement or migration needs to be rolled back, restore the backup made
by the updater (substitute its actual timestamped filename):

```bash
cp -p data/verity_db.sqlite3.backup.YYYYMMDD_HHMMSS data/verity_db.sqlite3
```

## Launching the app: `scripts/run_verity.sh`

```bash
scripts/run_verity.sh
scripts/run_verity.sh -d file-xxx
scripts/run_verity.sh --path /verity_db
scripts/run_verity.sh -- --instance-type mem1_ssd1_v2_x4
```

The launcher selects the newest image archive in the project root and the
newest database archive in the selected database folder, by DNAnexus creation
time. It prints the selected file IDs, starts the applet, and prints its job
ID. Watch startup with `dx watch <job-id>`, then open the Worker URL from the
DNAnexus job monitor page.

| Option | Default | Meaning |
|---|---|---|
| `-p PROJECT` | dev project | Project containing the applet and archives |
| `-i IMAGE_FILE_ID` | newest image in project root | Use a specific image archive |
| `-d DATA_FILE_ID` | newest database archive | Use a specific database archive |
| `--path DATA_FOLDER` | `/` | Folder searched for database archives; images remain in the root |
| `-- ARGS` | none | Extra arguments passed to `dx run` |

Terminate the previous app job if it is still running (`dx terminate <job-id>`)
before launching a replacement.

## Typical Cycle

```bash
scripts/update_verity_db.sh   # typically every 2 days
scripts/run_verity.sh
```

Remove obsolete or known-invalid archives from the project periodically so
they cannot be selected as the newest database. Keep a verified archive
available as the starting point for the next update.

## Updating the image

When the code changes, build and upload a new image by hand (see *Building a
Docker Image* in the main README):

```bash
podman build -t docker.io/library/eggd_verity:latest .
podman save --format docker-archive docker.io/library/eggd_verity:latest | gzip > verity_docker_image.tar.gz
dx upload verity_docker_image.tar.gz --path project-xxx:/
```

The launcher picks the newest image archive in the project root on its next
run.
