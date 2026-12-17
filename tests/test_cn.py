"""Public measurement fixtures, no target traffic or third-party access."""
import base64
from datetime import datetime, timedelta, timezone
import hashlib
import json
import shutil
import subprocess

from test_monitor import OfflineCase, ROOT


class ChinaTests(OfflineCase):
    def setUp(self):
        super().setUp()
        self.env["CN_CACHE_DIR"] = ""
        rules = ("[AutoProxy 0.2.9]\n||example.org\n@@||safe.example.org\n"
                 "||*.wild.example.net\n|https://exact.example.net/\n"
                 "||ignored.example.net/path\n/unsupported.*/\n")
        checksum = base64.b64encode(hashlib.md5(rules.encode()).digest()).decode().strip("=")
        rules = rules.replace("\n", f"\n! Checksum: {checksum}\n", 1)
        (self.work / "subscription").write_bytes(base64.b64encode(rules.encode()))
        self.history = self.work / "history.json"
        self.detail = self.work / "detail.json"
        self.fixture()

    def fixture(self, label="blocked", dns=2, reset=5, error=35, age=0, **overrides):
        now = datetime.now(timezone.utc) - timedelta(days=age)
        test = {"id": 42, "label": label, "created": now.strftime("%Y-%m-%dT%H:%M:%S.000Z")}
        report = {"url": "https://www.example.org", "found": True, "history": [test],
                  "stale": False, **overrides}
        self.history.write_text(json.dumps(report))
        control = {"location_country_id": 8, "host_ip": "192.0.2.18", "num_redirects": 0,
                   "curl_exit_value": 0, "http_code": 200}
        cn = {**control, "location_country_id": 10, "curl_exit_value": error,
              "http_code": 0 if error else 200}
        data = {"id": 42, "rows": [control, cn, cn],
                "explain": {"classes": [{"cls": "DNSPoisoning", "verdict": dns},
                                        {"cls": "ConnectionReset", "verdict": reset}]}}
        self.detail.write_text(json.dumps(data))
        return data

    def query(self, *hosts, flags=("--cn-only",), **env):
        cmd = ["bash", self.env["CHECKER"], "--json", *flags, *hosts]
        result = subprocess.run(cmd, env={**self.env, **env}, cwd=self.work,
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def evidence(self, **env):
        return self.query("www.example.org", **env)["china"][0]

    def test_piped_runner(self):
        self.stub("git", "touch used-git; exit 99")
        base = "https://raw.githubusercontent.com/steadyllm/reality_domain/main"
        cmd = f"curl -fsSL {base}/run.sh | bash"
        self.assertIn(cmd, (ROOT / "README.md").read_text().splitlines())
        out = self.execute(["bash", "-o", "pipefail", "-c", cmd], 0, {"DOWNLOAD": "ok"})
        self.assertIn("已跳过网段扫描", out)
        self.assertIn("GFWList=", out)
        calls = (self.work / "curl.args").read_text()
        self.assertIn(f"{base}/reality_target_check.sh", calls)
        self.assertIn(f"{base}/reality_cn.pl", calls)
        self.assertIn("en.greatfire.org/api/verdict", calls)
        self.assertFalse((self.work / "used-git").exists())
        self.assertFalse(list(self.work.glob("tmp.*")))

        args = cmd + " -s -- --cn-only --json www.example.org"
        result = subprocess.run(["bash", "-o", "pipefail", "-c", args], cwd=self.work,
                                env={**self.env, "DOWNLOAD": "ok"}, capture_output=True,
                                text=True, timeout=15, check=True)
        report = json.loads(result.stdout)
        self.assertEqual(report["mode"], "cn")
        self.assertEqual([r["domain"] for r in report["china"]], ["www.example.org"])
        self.assertFalse(list(self.work.glob("tmp.*")))

    def test_runner_fails_closed_and_cleans_up(self):
        for download, rc in [("partial", 22), ("corrupt", 1), ("helper", 1), ("ok", 1)]:
            with self.subTest(download=download):
                out = self.execute(["bash", self.env["RUNNER"], "--invalid"], rc,
                                   {"DOWNLOAD": download})
                if download in ("corrupt", "helper"):
                    self.assertIn("SHA-256 mismatch", out)
                if download == "ok":
                    self.assertIn("--invalid", out)
                self.assertFalse((self.work / "ran-unverified-code").exists())
                self.assertFalse(list(self.work.glob("tmp.*")))

    def test_minimal_perl(self):
        cache = self.work / "cache"
        for module in ("Digest/SHA.pm", "Digest/MD5.pm", "MIME/Base64.pm", "Encode.pm"):
            path = self.work / module
            path.parent.mkdir(exist_ok=True)
            path.write_text('die "missing module";\n')
        env = {"DOWNLOAD": "ok", "PERL5LIB": str(self.work), "CN_CACHE_DIR": str(cache)}
        cmd = ["bash", self.env["RUNNER"], "--cn-only", "--json", "www.example.org"]
        out = self.execute(cmd, 0, env)
        row = json.loads(out.splitlines()[0])["china"][0]
        self.assertEqual((row["gfwlist"], row["greatfire"], row["sni"]),
                         ("listed", "blocked", "suspected"))
        self.assertFalse(cache.exists())
        self.assertFalse(list(self.work.glob("tmp.*")))
        sub = self.work / "subscription"
        bad = base64.b64decode(sub.read_bytes()).replace(b"example.org", b"example.net")
        sub.write_bytes(base64.b64encode(bad))
        self.assertIn('"gfwlist":"unavailable"', self.execute(cmd, 0, env))

    def test_tampered_module(self):
        for module in ("JSON/PP.pm", "Time/Local.pm"):
            with self.subTest(module=module):
                path = self.work / module
                path.parent.mkdir()
                path.write_text('die "missing module";\n')
                out = self.execute(["bash", self.env["RUNNER"], "--cn-only", "localhost"],
                                   1, {"DOWNLOAD": "ok", "PERL5LIB": str(self.work)})
                self.assertIn("SHA-256 mismatch for lib/" + module, out)
                self.assertFalse(list(self.work.glob("tmp.*")))
                path.unlink()

    def test_openssl_fallback(self):
        # Use a PATH without sha256sum or shasum.
        for name in ("bash", "cat", "cp", "dirname", "mktemp", "perl", "rm"):
            (self.work / name).symlink_to(shutil.which(name, path=self.env["PATH"]))
        env = {"PATH": str(self.work), "OPENSSL": shutil.which("openssl", path="/usr/bin:/bin")}
        cmd = ["bash", self.env["RUNNER"], "--cn-only", "--json", "localhost"]
        self.assertIn('"greatfire":"skipped"', self.execute(cmd, 0, {**env, "DOWNLOAD": "ok"}))
        self.assertIn("SHA-256 mismatch", self.execute(cmd, 1, {**env, "DOWNLOAD": "corrupt"}))
        self.assertFalse(list(self.work.glob("tmp.*")))

    def test_dns_poison_takes_precedence_over_tls_failures(self):
        self.fixture(dns=5)
        row = self.evidence()
        self.assertEqual((row["dns"], row["sni"], row["https_reset"]),
                         ("poisoned", "unknown", "observed"))
        self.assertEqual(row["test_id"], 42)
        self.assertEqual(row["gfwlist"], "listed")
        self.assertNotIn("--http2", (self.work / "curl.args").read_text())

    def test_sni_suspicion_requires_matched_control_and_multiple_probes(self):
        self.assertEqual(self.evidence()["sni"], "suspected")
        data = self.fixture(error=56)
        self.assertEqual(self.evidence()["sni"], "unknown")
        data["rows"][1] = {**data["rows"][1], "curl_exit_value": 35}
        self.detail.write_text(json.dumps(data))
        self.assertEqual(self.evidence()["sni"], "suspected")
        for edits in [{"host_ip": "192.0.2.19"}, {"curl_exit_value": 28},
                      {"num_redirects": 1}, {"invalid_dns_server_dig_host_ip": "192.0.2.17"}]:
            data = self.fixture()
            data["rows"][1].update(edits)
            self.detail.write_text(json.dumps(data))
            self.assertEqual(self.evidence()["sni"], "unknown", edits)
        for missing in [0, 1]:
            data = self.fixture()
            data["rows"].pop(missing)
            self.detail.write_text(json.dumps(data))
            self.assertEqual(self.evidence()["sni"], "unknown")
        self.fixture(error=56, reset=1)
        self.assertEqual(self.evidence()["sni"], "unknown")
        self.fixture(dns=1)
        self.assertEqual(self.evidence()["sni"], "unknown")

    def test_subscription_scope_and_privacy(self):
        result = self.query("WWW.EXAMPLE.ORG.", "www.example.org", "safe.example.org",
                            "unrelatedexample.org", "other.wild.example.net", "exact.example.net",
                            "ignored.example.net", "127.0.0.1", "localhost", "db.internal")
        self.assertEqual([r["gfwlist"] for r in result["china"]],
                         ["listed", "except", "no_match", "listed", "listed", "no_match",
                          "skipped", "skipped", "skipped"])
        calls = (self.work / "curl.args").read_text()
        self.assertEqual(calls.count("gfwlist.txt"), 1)
        self.assertEqual(calls.count("path=https/www.example.org"), 1)
        self.assertNotIn("127.0.0.1", calls)
        self.assertNotIn("db.internal", calls)
        self.assertNotIn("localhost", calls)

    def test_no_data_stale_and_outages(self):
        self.fixture(found=False, history=[])
        row = self.evidence()
        self.assertEqual((row["greatfire"], row["sni"]), ("unknown", "unknown"))
        for options in [dict(age=95), dict(stale=True)]:
            self.fixture(**options)
            row = self.evidence()
            self.assertEqual((row["greatfire"], row["dns"]), ("stale", "unknown"))
        self.fixture()
        self.detail.write_text('{"id":11}')
        row = self.evidence()
        self.assertEqual((row["greatfire"], row["sni"]), ("blocked", "unknown"))
        self.history.write_text("<html>outage</html>")
        (self.work / "subscription").write_bytes(base64.b64encode(b"[AutoProxy 0.2.9]\n||example.org"))
        row = self.evidence()
        self.assertEqual((row["greatfire"], row["gfwlist"]), ("unavailable", "unavailable"))

    def test_latest_conclusive_record_is_used(self):
        self.fixture(label="not blocked", error=0, reset=2, age=2)
        report = json.loads(self.history.read_text())
        old = datetime.now(timezone.utc) - timedelta(days=10)
        report["history"].insert(0, {"label": "blocked", "id": 38,
                                    "created": old.strftime("%Y-%m-%dT%H:%M:%SZ")})
        report["history"].append({"label": "not enough data", "id": 45,
                                  "created": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")})
        self.history.write_text(json.dumps(report))
        row = self.evidence()
        self.assertEqual((row["test_id"], row["greatfire"], row["sni"]),
                         (42, "reachable", "not_observed"))

    def test_private_cache_and_default_off(self):
        host = "www.example.org"
        self.assertNotIn("china", self.query(host, flags=()))
        path = self.work / "curl.args"
        self.assertNotIn("greatfire", path.read_text())
        self.assertNotIn("gfwlist", path.read_text())
        cache = self.work / "cache"
        row = self.evidence(CN_CACHE_DIR=str(cache))
        before = path.read_text()
        self.assertEqual(row, self.evidence(CN_CACHE_DIR=str(cache)))
        self.assertEqual(before, path.read_text())
        self.assertEqual(cache.stat().st_mode & 0o777, 0o700)
        self.assertEqual(len(list(cache.iterdir())), 3)
        for f in cache.iterdir():
            self.assertEqual(f.stat().st_mode & 0o777, 0o600)
        combined = self.query(host, flags=("--cn",))
        self.assertEqual(combined["china"], [row])
        self.assertEqual(combined["domains"][0]["domain"], host)
        self.assertIn("china", self.query(flags=("--cn",)))
        self.assertEqual(self.query(host, flags=("--cn-only", "--scan"))["mode"], "cn")

    def test_monitor_change_alerts_and_recovery(self):
        self.configure()
        request = self.work / "request.message"
        self.invoke("--check", "--cn", "www.example.org")
        self.assertFalse(request.exists())
        self.invoke("--install", "--cn", "www.example.org")
        self.assertIn("CN_CHECK=1", self.conf.read_text())
        self.assertIn("SNI=suspected", request.read_text())
        request.unlink()
        self.invoke()
        self.assertFalse(request.exists())
        self.history.write_text("invalid")
        self.invoke()
        self.assertFalse(request.exists())
        self.fixture(label="not blocked", error=0, reset=2)
        self.detail.write_text("invalid")
        self.invoke()
        self.assertFalse(request.exists())
        self.fixture(label="not blocked", error=0, reset=2)
        self.invoke(TG_RC="22", expected=2)
        request.unlink()
        self.invoke()
        self.assertIn("GreatFire=reachable", request.read_text())
        request.unlink()
        self.fixture(dns=5)
        self.invoke("--no-cn")
        self.assertFalse(request.exists())
        self.invoke()
        self.assertIn("DNS=poisoned", request.read_text())
