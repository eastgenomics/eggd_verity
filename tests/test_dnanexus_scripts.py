import json
import os
import sqlite3
import subprocess
import sys
import tarfile
import time
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
UPDATE_SCRIPT = REPO_ROOT / "scripts" / "update_verity_db.sh"
RUN_SCRIPT = REPO_ROOT / "scripts" / "run_verity.sh"


@pytest.fixture
def dx_environment(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    dx_log = tmp_path / "dx_calls.jsonl"
    python_log = tmp_path / "python_calls.log"

    dx_script = bin_dir / "dx"
    dx_script.write_text(
        f"#!{sys.executable}\n"
        "import fnmatch\n"
        "import json\n"
        "import os\n"
        "import shutil\n"
        "import sys\n"
        "args = sys.argv[1:]\n"
        "with open(os.environ['DX_LOG'], 'a', encoding='utf-8') as log:\n"
        "    log.write(json.dumps(args) + '\\n')\n"
        "command = args[0]\n"
        "if command in ('whoami', 'select', 'watch'):\n"
        "    raise SystemExit(0)\n"
        "if command == 'find':\n"
        "    pattern = args[args.index('--name') + 1]\n"
        "    records = json.loads(os.environ.get('DX_FIND_JSON', '[]'))\n"
        "    records = [r for r in records if fnmatch.fnmatch(r['describe']['name'], pattern)]\n"
        "    print(json.dumps(records))\n"
        "elif command == 'download':\n"
        "    output = args[args.index('-o') + 1]\n"
        "    shutil.copyfile(os.environ['DX_ARCHIVE_FIXTURE'], output)\n"
        "elif command == 'upload':\n"
        "    print('file-uploaded')\n"
        "elif command == 'describe':\n"
        "    print(json.dumps({'id': args[1], 'name': args[1] + '.tar.gz', 'created': 1700000000000}))\n"
        "elif command == 'run':\n"
        "    print('job-test')\n"
        "else:\n"
        "    raise SystemExit('unexpected dx command: ' + command)\n",
        encoding="utf-8",
    )
    dx_script.chmod(0o755)

    jq_script = bin_dir / "jq"
    jq_script.write_text(
        f"#!{sys.executable}\n"
        "import json\n"
        "import sys\n"
        "query = sys.argv[-1]\n"
        "payload = sys.stdin.read()\n"
        "value = json.loads(payload)\n"
        "if 'max_by' in query:\n"
        "    if not value:\n"
        "        raise SystemExit(0)\n"
        "    item = max(value, key=lambda row: row['describe']['created'])\n"
        "    if '@tsv' in query:\n"
        "        print(f\"{item['id']}\\t{item['describe']['created']}\")\n"
        "    else:\n"
        "        print(item['id'])\n"
        "elif 'todate' in query:\n"
        "    print(f\"{value['name']} ({value['id']}, created test-time)\")\n"
        "else:\n"
        "    raise SystemExit('unexpected jq query: ' + query)\n",
        encoding="utf-8",
    )
    jq_script.chmod(0o755)

    python_wrapper = bin_dir / "verity-python"
    python_wrapper.write_text(
        f"#!{sys.executable}\n"
        "import os\n"
        "import subprocess\n"
        "import sys\n"
        "if sys.argv[1:2] == ['-']:\n"
        "    raise SystemExit(subprocess.call([os.environ['REAL_PYTHON'], *sys.argv[1:]]))\n"
        "with open(os.environ['PYTHON_LOG'], 'a', encoding='utf-8') as log:\n"
        "    log.write(' '.join(sys.argv[1:]) + '\\n')\n",
        encoding="utf-8",
    )
    python_wrapper.chmod(0o755)

    env = os.environ.copy()
    env.pop("VERITY_DATABASE_URL", None)
    env.update(
        {
            "PATH": f"{bin_dir}{os.pathsep}{env['PATH']}",
            "DX_LOG": str(dx_log),
            "PYTHON_LOG": str(python_log),
            "PYTHON": str(python_wrapper),
            "REAL_PYTHON": sys.executable,
        }
    )
    return env, dx_log, python_log


def make_database(path: Path, payload_size: int = 0) -> bytes:
    connection = sqlite3.connect(path)
    connection.execute("CREATE TABLE sample (value BLOB)")
    if payload_size:
        connection.execute("INSERT INTO sample VALUES (?)", (b"x" * payload_size,))
    connection.commit()
    connection.close()
    return path.read_bytes()


def make_archive(tmp_path: Path, database_bytes: bytes) -> Path:
    database_path = tmp_path / "source.sqlite3"
    database_path.write_bytes(database_bytes)
    archive_path = tmp_path / "source.tar.gz"
    with tarfile.open(archive_path, "w:gz") as archive:
        archive.add(database_path, arcname="verity_db.sqlite3")
    return archive_path


def find_record(file_id: str, created: int, name: str = "verity_db_20261106.tar.gz"):
    return {"id": file_id, "describe": {"created": created, "name": name}}


def run_update(tmp_path, dx_environment, archive, records, local_db, *options):
    env, dx_log, python_log = dx_environment
    env.update(
        {
            "DX_ARCHIVE_FIXTURE": str(archive),
            "DX_FIND_JSON": json.dumps(records),
            "VERITY_DB_PATH": str(local_db),
        }
    )
    result = subprocess.run(
        [str(UPDATE_SCRIPT), "-p", "project-test", *options],
        cwd=REPO_ROOT,
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )
    return result, dx_log, python_log


def read_dx_calls(dx_log: Path) -> list[list[str]]:
    if not dx_log.exists():
        return []
    return [
        json.loads(line) for line in dx_log.read_text(encoding="utf-8").splitlines()
    ]


def test_update_refuses_to_initialize_without_project_archive(tmp_path, dx_environment):
    local_db = tmp_path / "local.sqlite3"
    original = make_database(local_db)
    env, dx_log, _ = dx_environment
    env["DX_FIND_JSON"] = "[]"
    env["VERITY_DB_PATH"] = str(local_db)

    result = subprocess.run(
        [str(UPDATE_SCRIPT), "-p", "project-test"],
        cwd=REPO_ROOT,
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )

    assert result.returncode != 0
    assert "refusing to initialize" in result.stderr
    assert local_db.read_bytes() == original
    assert not list(tmp_path.glob("local.sqlite3.backup.*"))
    find_call = next(call for call in read_dx_calls(dx_log) if call[0] == "find")
    assert find_call[find_call.index("--path") + 1] == "project-test:/"


def test_update_rejects_smaller_remote_database_without_force(tmp_path, dx_environment):
    local_db = tmp_path / "local.sqlite3"
    original = make_database(local_db, payload_size=80_000)
    remote_bytes = make_database(tmp_path / "remote.sqlite3")
    archive = make_archive(tmp_path, remote_bytes)
    records = [find_record("file-newest", (int(time.time()) + 600) * 1000)]

    result, _, _ = run_update(tmp_path, dx_environment, archive, records, local_db)

    assert result.returncode != 0
    assert "downloaded database is smaller" in result.stderr
    assert "--force" in result.stderr
    assert local_db.read_bytes() == original
    assert not list(tmp_path.glob("local.sqlite3.backup.*"))


def test_update_rejects_newer_local_database_without_force(tmp_path, dx_environment):
    local_db = tmp_path / "local.sqlite3"
    original = make_database(local_db)
    remote_bytes = make_database(tmp_path / "remote.sqlite3", payload_size=50_000)
    archive = make_archive(tmp_path, remote_bytes)
    archive_created = int(time.time()) - 120
    os.utime(local_db, (archive_created + 60, archive_created + 60))
    records = [find_record("file-old", archive_created * 1000)]

    result, _, _ = run_update(tmp_path, dx_environment, archive, records, local_db)

    assert result.returncode != 0
    assert "local database timestamp" in result.stderr
    assert local_db.read_bytes() == original
    assert not list(tmp_path.glob("local.sqlite3.backup.*"))


def test_update_rejects_invalid_sqlite_before_replacing_local_db(
    tmp_path, dx_environment
):
    local_db = tmp_path / "local.sqlite3"
    original = make_database(local_db)
    archive = make_archive(tmp_path, b"not a SQLite database")
    records = [find_record("file-invalid", (int(time.time()) + 600) * 1000)]

    result, _, _ = run_update(
        tmp_path, dx_environment, archive, records, local_db, "--force"
    )

    assert result.returncode != 0
    assert "failed SQLite integrity_check" in result.stderr
    assert local_db.read_bytes() == original
    assert not list(tmp_path.glob("local.sqlite3.backup.*"))


def test_force_backs_up_local_db_and_uploads_to_selected_folder(
    tmp_path, dx_environment
):
    local_db = tmp_path / "local.sqlite3"
    original = make_database(local_db, payload_size=80_000)
    remote_bytes = make_database(tmp_path / "remote.sqlite3")
    archive = make_archive(tmp_path, remote_bytes)
    records = [
        find_record("file-older", (int(time.time()) + 500) * 1000),
        find_record("file-newest", (int(time.time()) + 600) * 1000),
    ]

    result, dx_log, python_log = run_update(
        tmp_path,
        dx_environment,
        archive,
        records,
        local_db,
        "--path",
        "reports/",
        "--force",
    )

    assert result.returncode == 0, result.stderr
    assert local_db.read_bytes() == remote_bytes
    backups = list(tmp_path.glob("local.sqlite3.backup.*"))
    assert len(backups) == 1
    assert backups[0].read_bytes() == original
    calls = read_dx_calls(dx_log)
    find_call = next(call for call in calls if call[0] == "find")
    download_call = next(call for call in calls if call[0] == "download")
    upload_call = next(call for call in calls if call[0] == "upload")
    assert find_call[find_call.index("--path") + 1] == "project-test:/reports/"
    assert download_call[1] == "file-newest"
    assert upload_call[upload_call.index("--path") + 1] == "project-test:/reports/"
    assert "-m alembic upgrade head" in python_log.read_text(encoding="utf-8")
    assert "-m data.pipeline --created_after=-2w" in python_log.read_text(
        encoding="utf-8"
    )


def test_launcher_searches_database_in_selected_folder(tmp_path, dx_environment):
    env, dx_log, _ = dx_environment
    env["DX_FIND_JSON"] = json.dumps(
        [
            find_record("file-image", 10, "verity_docker_image.tar.gz"),
            find_record("file-database", 20, "verity_db_latest.tar.gz"),
        ]
    )

    result = subprocess.run(
        [str(RUN_SCRIPT), "-p", "project-test", "--path", "reports/"],
        cwd=REPO_ROOT,
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    find_calls = [call for call in read_dx_calls(dx_log) if call[0] == "find"]
    paths = [call[call.index("--path") + 1] for call in find_calls]
    assert paths == ["project-test:/", "project-test:/reports/"]
    run_call = next(call for call in read_dx_calls(dx_log) if call[0] == "run")
    assert "-iimage=file-image" in run_call
    assert "-idata=file-database" in run_call
