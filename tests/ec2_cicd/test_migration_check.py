"""Executes the REAL templates/deploy/check-migrations.php on fixture migrations (local php, or the php:8.4-cli image).
Skipped explicitly when neither is available, unless SE_REQUIRE_DOCKER=1."""
import os, pathlib, shutil, subprocess, tempfile, unittest
from common import ROOT

SCRIPT = ROOT / "skills/ec2-cicd/templates/deploy/check-migrations.php"
PHP = shutil.which("php")
DOCKER = not os.environ.get("SE_SKIP_DOCKER") and shutil.which("docker") and \
    subprocess.run(["docker", "info"], capture_output=True).returncode == 0

def run(files, workdir):
    if PHP:
        cmd = [PHP, str(SCRIPT), *files]
    else:
        cmd = ["docker", "run", "--rm", "-v", f"{SCRIPT}:/c.php:ro", "-v", f"{workdir}:/m:ro", "-w", "/m",
               "php:8.4-cli", "php", "/c.php", *files]
    return subprocess.run(cmd, capture_output=True, text=True, cwd=workdir)

def migration(up_body, down_body="", header=""):
    return f"""<?php
{header}
use Illuminate\\Database\\Migrations\\Migration;
use Illuminate\\Database\\Schema\\Blueprint;
use Illuminate\\Support\\Facades\\DB;
use Illuminate\\Support\\Facades\\Schema;

return new class extends Migration {{
    public function up(): void
    {{
{up_body}
    }}

    public function down(): void
    {{
{down_body}
    }}
}};
"""

CASES = {
    "create_table": (migration(
        "        Schema::create('invoices', function (Blueprint $t) { $t->id(); $t->string('ref'); });",
        "        Schema::dropIfExists('invoices');"), 0, ""),
    "add_column": (migration(
        "        Schema::table('invoices', function (Blueprint $t) { $t->string('note')->nullable(); });",
        "        Schema::table('invoices', function (Blueprint $t) { $t->dropColumn('note'); });"), 0, ""),
    "drop_column": (migration(
        "        Schema::table('invoices', function (Blueprint $t) { $t->dropColumn('legacy'); });"), 1, "dropColumn()"),
    "drop_table": (migration("        Schema::dropIfExists('old_invoices');"), 1, "dropIfExists()"),
    "rename_column": (migration(
        "        Schema::table('invoices', function (Blueprint $t) { $t->renameColumn('a', 'b'); });"), 1, "renameColumn()"),
    "rename_table": (migration("        Schema::rename('a', 'b');"), 1, "rename()"),
    "change_type": (migration(
        "        Schema::table('invoices', function (Blueprint $t) { $t->text('ref')->change(); });"), 1, "change()"),
    "raw_sql": (migration("        DB::statement('ALTER TABLE invoices DROP COLUMN legacy');"), 1, "SQL destructif"),
    "raw_sql_truncate": (migration('        DB::unprepared("TRUNCATE TABLE audit");'), 1, "SQL destructif"),
    "raw_sql_safe": (migration("        DB::statement('CREATE INDEX CONCURRENTLY idx_ref ON invoices (ref)');"), 0, ""),
    "annotated": (migration(
        "        // ec2-cicd: destructive-ok colonne inutilisée depuis la release du 2026-11-02\n"
        "        Schema::table('invoices', function (Blueprint $t) { $t->dropColumn('legacy'); });"), 0, ""),
    "annotation_without_reason": (migration(
        "        // ec2-cicd: destructive-ok\n"
        "        Schema::table('invoices', function (Blueprint $t) { $t->dropColumn('legacy'); });"), 1, "dropColumn()"),
    "word_in_comment_only": (migration(
        "        // on ne fait pas ->dropColumn('x') ici\n"
        "        Schema::table('invoices', function (Blueprint $t) { $t->string('y')->nullable(); });"), 0, ""),
    "classic_class_syntax": ("""<?php
use Illuminate\\Database\\Migrations\\Migration;
class AddThing extends Migration {
    public function up() { Schema::table('t', function ($t) { $t->dropColumn('x'); }); }
    public function down() { }
}
""", 1, "dropColumn()"),
}

@unittest.skipUnless(PHP or DOCKER or os.environ.get("SE_REQUIRE_DOCKER"), "php/docker not available: check-migrations.php NOT executed")
class MigrationCheckTests(unittest.TestCase):
    def test_each_case(self):
        with tempfile.TemporaryDirectory() as d:
            for name, (code, rc, needle) in CASES.items():
                (pathlib.Path(d) / f"{name}.php").write_text(code)
            for name, (code, rc, needle) in CASES.items():
                with self.subTest(case=name):
                    r = run([f"{name}.php"], d)
                    self.assertEqual(r.returncode, rc, r.stdout + r.stderr)
                    if needle:
                        self.assertIn(needle, r.stdout)
                        self.assertIn(f"{name}.php:", r.stdout)

    def test_down_is_ignored_and_line_number_points_to_up(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "m.php"
            p.write_text(migration("        Schema::table('t', function ($b) { $b->dropColumn('x'); });",
                                   "        Schema::table('t', function ($b) { $b->dropColumn('y'); });"))
            r = run(["m.php"], d)
            self.assertEqual(r.returncode, 1)
            self.assertEqual(r.stdout.count("dropColumn()"), 1, "only the up() occurrence is reported")

    def test_several_files_report_every_offender(self):
        with tempfile.TemporaryDirectory() as d:
            for n in ("a", "b", "ok"):
                code = CASES["drop_column" if n != "ok" else "add_column"][0]
                (pathlib.Path(d) / f"{n}.php").write_text(code)
            r = run(["a.php", "b.php", "ok.php"], d)
            self.assertEqual(r.returncode, 1)
            self.assertIn("a.php:", r.stdout); self.assertIn("b.php:", r.stdout); self.assertNotIn("ok.php:", r.stdout)

    def test_no_argument_is_a_usage_error_and_unreadable_file_fails(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(run([], d).returncode, 2)
            r = run(["missing.php"], d)
            self.assertEqual(r.returncode, 1); self.assertIn("illisible", r.stdout)

if __name__ == "__main__":
    unittest.main()
