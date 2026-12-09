import os
import subprocess
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BACKUPS_OPT = ROOT / 'backups' / 'opt' / 'backups'
COMMON_SH = BACKUPS_OPT / 'lib' / 'common.sh'


def _bash_env(tmp_path: Path) -> dict[str, str]:
    env = os.environ.copy()
    env.update({
        'BACKUP_ETC': str(tmp_path / 'etc'),
        'BACKUP_LOG_DIR': str(tmp_path / 'logs'),
        'BACKUP_STATE_DIR': str(tmp_path / 'status'),
        'BACKUP_RUNNING_DIR': str(tmp_path / 'running'),
        'BACKUP_STAGING_DIR': str(tmp_path / 'staging'),
        'BACKUP_LOCK_DIR': str(tmp_path / 'locks'),
        'TAR_CHANGE_RETRIES': '1',
        'TAR_CHANGE_RETRY_DELAY': '0',
    })
    return env


def test_backup_shell_scripts_syntax():
    scripts = sorted(BACKUPS_OPT.rglob('*.sh'))
    assert scripts
    for script in scripts:
        result = subprocess.run(['bash', '-n', str(script)], capture_output=True, text=True)
        assert result.returncode == 0, f'{script}: {result.stderr}'


def test_tar_create_live_safe_clean_archive(tmp_path):
    src = tmp_path / 'src'
    src.mkdir()
    (src / 'table.dbf').write_bytes(b'hello dbf data' * 100)
    archive = tmp_path / 'out.tar.gz'
    log_file = tmp_path / 'test.log'

    script = f"""
    source "{COMMON_SH}"
    LOG="{log_file}"
    tar_create_live_safe "{archive}" -C "{src}" table.dbf
    verify_tgz "{archive}"
    printf 'RC=%s LIVE=%s\\n' "$TAR_LAST_RC" "$TAR_HAD_LIVE_CHANGES"
    """
    result = subprocess.run(['bash', '-c', script], env=_bash_env(tmp_path), capture_output=True, text=True)
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'RC=0 LIVE=0' in result.stdout
    assert archive.is_file()


def test_tar_create_live_safe_tolerates_live_file_change(tmp_path):
    src = tmp_path / 'src'
    src.mkdir()
    target = src / 'audittrail.dbf'
    target.write_bytes(b'A' * (40 * 1024 * 1024))
    archive = tmp_path / 'out.tar.gz'
    log_file = tmp_path / 'test.log'

    stop = threading.Event()

    def mutate():
        while not stop.is_set():
            with open(target, 'r+b') as handle:
                handle.seek(0)
                handle.write(b'B' * 4096)
            time.sleep(0.005)

    worker = threading.Thread(target=mutate, daemon=True)
    worker.start()
    try:
        script = f"""
        source "{COMMON_SH}"
        LOG="{log_file}"
        tar_create_live_safe "{archive}" -C "{src}" audittrail.dbf
        verify_tgz "{archive}"
        printf 'RC=%s LIVE=%s\\n' "$TAR_LAST_RC" "$TAR_HAD_LIVE_CHANGES"
        """
        result = subprocess.run(['bash', '-c', script], env=_bash_env(tmp_path), capture_output=True, text=True)
    finally:
        stop.set()
        worker.join(timeout=5)

    assert result.returncode == 0, result.stdout + result.stderr
    assert archive.is_file()
    # Either tar happened to win the race (RC=0) or detected live writes (RC=1) and recovered cleanly.
    assert ('RC=1 LIVE=1' in result.stdout) or ('RC=0 LIVE=0' in result.stdout)
    if 'RC=1 LIVE=1' in result.stdout:
        assert 'continuing to integrity check' in log_file.read_text()


def test_tar_create_live_safe_fails_on_fatal_error(tmp_path):
    src = tmp_path / 'src'
    src.mkdir()
    archive = tmp_path / 'out.tar.gz'
    log_file = tmp_path / 'test.log'

    script = f"""
    source "{COMMON_SH}"
    LOG="{log_file}"
    if tar_create_live_safe "{archive}" -C "{src}" missing.dbf; then
      exit 99
    fi
    printf 'RC=%s\\n' "$TAR_LAST_RC"
    """
    result = subprocess.run(['bash', '-c', script], env=_bash_env(tmp_path), capture_output=True, text=True)
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'RC=2' in result.stdout
    assert not archive.exists()


def test_wait_for_files_stable_waits_for_growing_file_and_times_out_on_empty(tmp_path):
    log_file = tmp_path / 'wait.log'
    bak = tmp_path / 'MyNewData_backup.bak'
    bak.write_bytes(b'')

    def finish_writing():
        time.sleep(0.2)
        bak.write_bytes(b'partial')
        time.sleep(0.2)
        bak.write_bytes(b'complete backup payload')

    writer = threading.Thread(target=finish_writing, daemon=True)
    writer.start()
    try:
        script = f"""
        source "{COMMON_SH}"
        LOG="{log_file}"
        wait_for_files_stable 10 1 30 "{bak}"
        """
        result = subprocess.run(['bash', '-c', script], env=_bash_env(tmp_path), capture_output=True, text=True)
    finally:
        writer.join(timeout=5)

    assert result.returncode == 0, result.stdout + result.stderr
    assert bak.read_bytes() == b'complete backup payload'

    # Empty file must time out cleanly
    empty_bak = tmp_path / 'empty.bak'
    empty_bak.write_bytes(b'')
    timeout_script = f"""
    source "{COMMON_SH}"
    LOG="{log_file}"
    wait_for_files_stable 1 1 30 "{empty_bak}"
    """
    timeout_result = subprocess.run(['bash', '-c', timeout_script], env=_bash_env(tmp_path), capture_output=True, text=True)
    assert timeout_result.returncode != 0
