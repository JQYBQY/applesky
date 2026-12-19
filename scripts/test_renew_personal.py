import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import renew_personal as job


class RenewalTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.stage = root / 'personal-builds' / 'AS99-123456789abc'
        (self.stage/'AppleSky').mkdir(parents=True)
        (self.stage/'AppleSky.xcodeproj').mkdir()
        (self.stage/'AppleSky.xcodeproj/project.pbxproj').write_text('project')
        self.target = dict(stage=self.stage.name, expiry=100000, build='99', version='1',
                           bundle='personal', inputs=job.inputs(self.stage))
        self.now = 90000
        clock = patch.object(job.time, 'time', return_value=self.now)
        clock.start()
        self.addCleanup(clock.stop)
        self.new = 700000
        for key, value in dict(ROOT=root, STATE=root/'state', STATUS=root/'status').items():
            ctx = patch.object(job, key, value)
            ctx.start()
            self.addCleanup(ctx.stop)
        job.save(job.STATE, self.target)

    @patch.object(job, 'check_phone')
    def test_idle_does_not_query_phone(self, phone):
        self.target['expiry'] = self.now + job.LEAD + 1
        self.assertEqual(job.renew(self.target, self.now), ('ready', self.now + 1))
        phone.assert_not_called()

    def test_source_change_refused(self):
        (self.stage/'AppleSky/new.swift').touch()
        with self.assertRaises(ValueError):
            job.renew(self.target, self.now)

    @patch.object(job, 'device')
    def test_do_not_overwrite_newer_or_missing_build(self, device):
        for apps in [[], [dict(name='AppleSky', bundleIdentifier='personal', version='1', bundleVersion='100')]]:
            device.return_value = dict(apps=apps)
            with self.assertRaises(ValueError):
                job.check_phone(self.target)

    @patch.object(job, 'device')
    @patch.object(job, 'verify', return_value=100000)
    @patch.object(job, 'check_phone')
    @patch.object(job, 'issue', return_value=None)
    def test_unchanged_profile_waits(self, issue, phone, verify, device):
        self.assertEqual(job.renew(self.target, self.now)[0], 'awaiting-longer-profile')
        device.assert_not_called()

    @patch.object(job, 'issue')
    @patch.object(job, 'check_phone')
    @patch.object(job, 'verify', side_effect=[100000, 700000, 100000, 700000])
    @patch.object(job, 'device', side_effect=[subprocess.CalledProcessError(1, 'install'), {}])
    def test_retry_pending_after_failed_install(self, device, verify, phone, issue):
        self.target['pending'] = self.new
        job.save(job.STATE, self.target)
        with self.assertRaises(subprocess.CalledProcessError):
            job.renew(self.target, self.now)
        self.assertEqual(json.loads(job.STATE.read_bytes())['expiry'], 100000)
        self.assertEqual(job.renew(self.target, self.now+900), ('renewed', self.new-job.LEAD))
        self.assertEqual(json.loads(job.STATE.read_bytes())['expiry'], self.new)
        self.assertEqual(phone.call_count, 6)
        issue.assert_not_called()

    @patch.object(job, 'verify', return_value=100000)
    @patch.object(job, 'sign')
    def test_signing_does_not_stage_same_expiry(self, sign, verify):
        self.target.update(team='team', udid='phone')
        self.assertIsNone(job.issue(self.target, self.stage, self.stage/job.PRODUCT))
        self.assertNotIn('pending', self.target)
        sign.assert_called_once()

    @patch.object(job, 'verify', return_value=700000)
    @patch.object(job, 'sign')
    def test_refresh_builds_from_exact_copy(self, sign, verify):
        def build(work, *args):
            self.assertEqual(job.inputs(work), self.target['inputs'])
            (work/job.PRODUCT).mkdir(parents=True)
        sign.side_effect = build
        self.target.update(team='team', udid='phone')
        self.assertEqual(job.issue(self.target, self.stage, self.stage/job.PRODUCT), self.new)
        self.assertEqual(json.loads(job.STATE.read_bytes())['pending'], self.new)
        self.assertTrue((self.stage/'renewal-700000.app').is_dir())

    @patch.object(job, 'renew', side_effect=subprocess.TimeoutExpired('devicectl', 40))
    def test_timeout_cooldown(self, renew):
        self.assertEqual(job.scheduled(), 1)
        self.assertEqual(job.scheduled(), 0)
        renew.assert_called_once()


if __name__ == '__main__':
    unittest.main()
