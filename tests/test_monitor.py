"""Offline regression tests. No network, root access, real cron or Telegram."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MONITOR = ROOT / "reality_target_monitor.sh"


class OfflineCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.conf = self.work / "monitor.conf"
        self.log = self.work / "monitor.log"
        self.cron = self.work / "cron"
        self.env = {
            "PATH": f"{self.work}:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(self.work), "TMPDIR": str(self.work),
            "REALITY_MONITOR_CONF": str(self.conf),
            "REALITY_MONITOR_LOG": str(self.log),
            "REALITY_MONITOR_STATE": str(self.work / "state"),
            "OPENSSL": "openssl", "HTTP": "200|", "HTTP_RC": "0",
            "TG_REPLY": '{"ok":true}', "TG_RC": "0", "LC_ALL": "C.UTF-8",
            "CHECKER": str(ROOT / "reality_target_check.sh"),
            "HELPER": str(ROOT / "reality_cn.pl"),
            "RUNNER": str(ROOT / "run.sh"),
        }
        self.stub("id", "echo 0")
        self.stub("install", "touch installed")
        self.stub("crontab", """
if [ "$1" = -l ]; then
    [ -f cron ] || { echo 'no crontab for root' >&2; exit 1; }
    cat cron
else
    cat > cron
fi
""")
        self.stub("getent", "echo '192.0.2.41 STREAM mock'")
        self.stub("openssl", """
case "$1" in
  version) echo "OpenSSL 3.2.0" ;;
  s_client) echo "Server certificate TLSv1.3 X25519"
            echo "ALPN protocol: h2"
            echo "Verify return code: 0 (ok)" ;;
  x509) cat >/dev/null; echo "notAfter=Dec 31 00:00:00 2099 GMT" ;;
  *) exit 99 ;;
esac
""")
        self.stub("curl", r"""
printf '%s\n' "$*" >> curl.args
case "$*" in
  '-q -V') echo 'curl OpenSSL/3' ;;
  *'--config -'*)
    [ -z "$TG_TOKEN$TG_CHAT" ] || exit 98
    cat > request.config
    cat <&3 > request.message
    printf '%s' "$TG_REPLY"
    exit "$TG_RC" ;;
  *raw.githubusercontent.com/gfwlist/*) cat subscription ;;
  *raw.githubusercontent.com/steadyllm/reality_domain/main/run.sh) cat "$RUNNER" ;;
  *en.greatfire.org/api/verdict*) cat history.json ;;
  *en.greatfire.org/api/test*) cat detail.json ;;
  *raw.githubusercontent.com*)
    [ "$3" = -o ] || exit 99
    if [ "$DOWNLOAD" = ok ] || [ "$DOWNLOAD" = helper ]; then
        case "$2" in
          */reality_cn.pl)
            if [ "$DOWNLOAD" = helper ]; then
                echo 'bad helper' > "$4"
            else
                cp "$HELPER" "$4"
            fi ;;
          *) cp "$CHECKER" "$4" ;;
        esac
    else
        echo 'touch ran-unverified-code' > "$4"
        [ "$DOWNLOAD" != partial ] || exit 22
    fi ;;
  *'--http2'*)
    case "$*" in
      *time_connect*) echo '200|0.001|0.003|' ; exit 0 ;;
    esac
    case "$*" in *' -I '*|*' -sI '*) exit 99 ;; esac
    printf '%s' "$HTTP"
    exit "$HTTP_RC" ;;
  *) exit 99 ;;
esac
""")

    def stub(self, name, body):
        path = self.work / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o700)

    def invoke(self, *args, expected=0, **env):
        return self.execute(["bash", str(MONITOR), *args], expected, env)

    def execute(self, command, expected, env):
        result = subprocess.run(command, cwd=self.work, env={**self.env, **env},
                                capture_output=True, text=True, timeout=15)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, expected, output)
        return output

    def configure(self):
        # Deliberately short, synthetic values. No real credentials required.
        self.fake = "0:" + "offline"
        self.conf.write_text(f"""# test
TARGETS = "www.example.org"
NODE_NAME='test node'
TG_TOKEN="{self.fake}"
TG_CHAT="-123"
WARN_DAYS=14
UI_LANG="en"
""")
        self.conf.chmod(0o600)


class MonitorTests(OfflineCase):
    def test_one_off_success_ignores_config_and_does_not_send(self):
        self.conf.write_text("invalid setting\n")
        out = self.invoke("--check", "https://www.example.org:443/path")
        self.assertIn("正常：www.example.org", out)
        self.assertNotIn("告警", out)
        self.assertFalse(self.log.exists())
        self.assertFalse((self.work / "state").exists())
        self.assertFalse((self.work / "request.config").exists())

    def test_health_status(self):
        self.conf.write_text('TARGETS="www.example.org"\n')
        for http, rc in [("200|", 0), ("204|", 0), ("301|https://example.org/a", 0),
                         ("302|https://other.invalid/", 1), ("302|", 1),
                         ("403|", 1), ("503|", 1), ("000|", 1), ("", 1)]:
            with self.subTest(http=http):
                out = self.invoke("--en", HTTP=http, expected=rc)
                self.assertEqual("All targets healthy" in out, rc == 0)
        self.invoke("--check", "www.example.org", HTTP_RC="28", expected=1)
        self.invoke("--check", "www.example.org", HTTP_RC="63")

    def test_invalid_inputs_are_rejected_before_io(self):
        for bad in ["-bad", "example..org", "a" * 64 + ".org", "x y", "x\nz",
                    'x"y', "*", "x;bad", "$(hostname)", "a-.org"]:
            with self.subTest(bad=bad):
                self.invoke("--install", bad, expected=1)
        self.assertFalse(self.conf.exists())
        self.assertFalse((self.work / "installed").exists())
        self.invoke("--check", "www.example.org", TIMEOUT="bad", expected=1)
        for line in ["UNKNOWN=value", 'TARGETS="not_a_domain"', 'TG_CHAT="bad value"',
                     'TG_TOKEN="bad value"', 'WARN_DAYS="bad"', "touch unexpected"]:
            self.conf.write_text('TARGETS="www.example.org"\n' + line + "\n")
            self.invoke(expected=1)
        self.assertFalse((self.work / "unexpected").exists())
        self.assertFalse((self.work / "state").exists())

    def test_telegram_delivery_and_privacy(self):
        self.configure()
        out = self.invoke("--test")
        config = (self.work / "request.config").read_text()
        self.assertIn(self.fake, config)
        self.assertIn("chat_id=-123", config)
        self.assertIn("[test node]", (self.work / "request.message").read_text())
        public = out + self.log.read_text() + (self.work / "curl.args").read_text()
        self.assertNotIn(self.fake, public)
        self.assertNotIn("-123", public)
        for reply in ['{"ok":false}', 'not JSON', '{"ok":"true"}', '{}']:
            self.invoke("--test", TG_REPLY=reply, expected=2)
        self.invoke("--test", TG_RC="22", expected=2)
        self.invoke(HTTP="503|", TG_RC="28", expected=2)
        self.invoke(HTTP="503|", expected=1)
        self.assertIn("503", (self.work / "request.message").read_text())
        self.conf.write_text('TARGETS="www.example.org"\n')
        self.invoke("--test", expected=2)

    def test_config_creation_update_and_cron(self):
        self.stub("mv", """
[ "$1" = -f ] || exit 99
find "$2" -perm 0600 | grep -q . || exit 98
exec /bin/mv "$@"
""")
        self.invoke("--install", "www.example.org")
        self.assertEqual(self.conf.stat().st_mode & 0o777, 0o600)
        self.invoke()
        self.configure()
        other = "0 1 * * * /usr/local/bin/reality-target-monitor-backup\n"
        with self.cron.open("a") as f:
            f.write(other)
        self.invoke("--install", "www.example.net", "www.example.org")
        self.assertEqual(self.cron.read_text().count("reality-target-monitor "), 1)
        self.assertIn(self.fake, self.conf.read_text())
        self.assertEqual(self.conf.stat().st_mode & 0o777, 0o600)
        self.assertIn("www.example.net", self.invoke("--test"))
        previous = self.conf.read_bytes()
        self.stub("mv", "exit 1")
        self.invoke("--install", "www.example.org", expected=1)
        self.assertEqual(self.conf.read_bytes(), previous)
        self.assertFalse(list(self.work.glob("*.tmp.*")))
        self.invoke("--uninstall")
        self.assertEqual(self.cron.read_text(), other)

    def test_documented_download(self):
        cmd = next(line for line in (ROOT / "README.md").read_text().splitlines()
                   if line.startswith("(f=$(mktemp -d)"))
        for download, rc in [("partial", 22), ("corrupt", 1), ("helper", 1), ("ok", 0)]:
            with self.subTest(download=download):
                out = self.execute(["bash", "-c", cmd], rc, {"DOWNLOAD": download})
                self.assertFalse((self.work / "ran-unverified-code").exists())
                self.assertFalse(list(self.work.glob("tmp.*")))
                if not rc:
                    self.assertIn("已跳过网段扫描", out)
        offline = cmd.replace("--builtin-only)", "--cn-only --json localhost)")
        out = self.execute(["bash", "-c", offline], 0, {"DOWNLOAD": "ok"})
        self.assertIn('"greatfire":"skipped"', out)
        self.assertFalse(list(self.work.glob("tmp.*")))

    def test_pre_commit_checks_index_without_printing_values(self):
        def git(*args):
            self.execute(["git", *args], 0, {})

        git("init", "-q")
        (self.work / ".gitignore").write_bytes((ROOT / ".gitignore").read_bytes())
        hook = [str(ROOT / ".githooks/pre-commit")]
        sample = self.work / "sample.txt"
        sample.write_text('TG_TOKEN=""\n')
        git("add", ".gitignore", "sample.txt")
        self.execute(hook, 0, {})
        for fake in ["0" * 6 + ":" + "x" * 30, "gh" + "p_" + "x" * 36,
                     "-----BEGIN " + "PRIVATE KEY-----", "api_key=" + "x" * 20]:
            sample.write_text(fake)
            git("add", "sample.txt")
            sample.write_text("clean working copy")
            report = self.execute(hook, 1, {})
            self.assertIn("sample.txt", report)
            self.assertNotIn(fake, report)
        git("add", "sample.txt")
        self.execute(hook, 0, {})
        for name in [".env", "reality-monitor.conf.tmp.123", "test.key", "test.log"]:
            (self.work / name).write_text("local only")
            git("add", "-f", name)
            self.execute(hook, 1, {})
            git("rm", "--cached", "-q", name)


if __name__ == "__main__":
    unittest.main()
