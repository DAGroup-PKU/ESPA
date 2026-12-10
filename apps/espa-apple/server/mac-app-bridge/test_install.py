"""Offline installer checks; no app access, signing, compilation, or launchctl."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("bridge_installer", Path(__file__).with_name("install.py"))
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


def bundle(root, app_helper=False):
    app = root/(installer.APP_HELPER_NAME if app_helper else installer.APP_NAME)
    name = installer.APP_HELPER_EXECUTABLE if app_helper else installer.EXECUTABLE
    executable = app/"Contents/MacOS"/name
    executable.parent.mkdir(parents=True)
    executable.write_text("offline executable fixture")
    executable.chmod(0o700)
    with (app/"Contents/Info.plist").open("wb") as file:
        plistlib.dump({"CFBundleIdentifier": "org.dapa.appbridge" if app_helper else "org.dapa.maccontrol", "CFBundleExecutable": name, "CFBundleVersion":installer.APP_HELPER_VERSION if app_helper else "1", "NSAppleEventsUsageDescription":"Fixture Automation usage", "NSRemindersUsageDescription":"Fixture Reminders usage", "NSRemindersFullAccessUsageDescription":"Fixture Reminders usage", "NSCalendarsUsageDescription":"Fixture Calendar usage", "NSCalendarsFullAccessUsageDescription":"Fixture Calendar usage"}, file)
    (app/'Contents/_CodeSignature').mkdir()
    (app/'Contents/_CodeSignature/CodeResources').write_text('offline signature fixture')
    if app_helper:
        (app/"Contents/Resources").mkdir()
        (app/"Contents/Resources/apps.js").write_text("fixture apps.js")
    return app


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.calls = []

    def tearDown(self):
        self.temp.cleanup()

    def runner(self, args, **kwargs):
        self.calls.append(args)
        return subprocess.CompletedProcess(args, 0, plistlib.dumps({"com.apple.security.automation.apple-events":True, "com.apple.security.personal-information.calendars":True}))

    def test_prebuilt_is_verified_without_compiler(self):
        packaged = bundle(self.root/"package")
        destination = self.root/"installed"
        destination.mkdir()
        installer.prepare_app(self.root/"package", destination, runner=self.runner)
        self.assertTrue((destination/installer.APP_NAME/"Contents/MacOS"/installer.EXECUTABLE).is_file())
        self.assertEqual(len(self.calls), 2)
        self.assertTrue(all(call[0] == "/usr/bin/codesign" and "--verify" in call for call in self.calls))
        self.assertTrue(packaged.exists())

    def compatibility(self,source,app,**changes):
        value={'schemaVersion':1,'protocolVersion':installer.DESKTOP_PROTOCOL_VERSION,'sourceSha256':installer.DESKTOP_SOURCE_SHA256,'entries':[{'files':installer.bundle_file_hashes(app)}]}
        value.update(changes)
        (source/'desktop-helper-compatibility.json').write_text(json.dumps(value))

    def desktop_pair(self):
        source=self.root/'package';packaged=bundle(source)
        destination=self.root/'installed';existing=bundle(destination)
        (existing/'Contents/MacOS'/installer.EXECUTABLE).write_text('known previous signed native binary')
        return source,packaged,destination,existing

    def test_trusted_full_manifest_preserves_previous_binary_identity(self):
        source,_,destination,existing=self.desktop_pair()
        self.compatibility(source,existing)
        before=installer.bundle_file_hashes(existing)
        inode=existing.stat().st_ino
        installer.prepare_app(source,destination,runner=self.runner)
        self.assertEqual(before,installer.bundle_file_hashes(existing))
        self.assertEqual(inode,existing.stat().st_ino)
        self.assertTrue(any(call[-1]==str(existing.resolve()) and '--verify' in call for call in self.calls))

    def test_byte_identical_new_artifact_is_preserved_without_registry(self):
        source=self.root/'package';packaged=bundle(source)
        destination=self.root/'installed';existing=bundle(destination)
        self.assertEqual(installer.bundle_file_hashes(packaged),installer.bundle_file_hashes(existing))
        inode=existing.stat().st_ino
        installer.prepare_app(source,destination,runner=self.runner)
        self.assertEqual(inode,existing.stat().st_ino)

    def test_unknown_existing_helper_is_replaced_not_trusted_by_version(self):
        source,packaged,destination,existing=self.desktop_pair()
        expected=installer.bundle_file_hashes(packaged)
        installer.prepare_app(source,destination,runner=self.runner)
        self.assertEqual(expected,installer.bundle_file_hashes(existing))

    def test_tampered_or_extra_files_in_known_helper_are_replaced(self):
        for extra in (False,True):
            directory=self.root/str(extra);directory.mkdir()
            source=directory/'package';packaged=bundle(source)
            destination=directory/'installed';existing=bundle(destination)
            self.compatibility(source,existing)
            if extra:(existing/'Contents/extra-command').write_text('unexpected')
            else:(existing/'Contents/MacOS'/installer.EXECUTABLE).write_text('changed binary')
            installer.prepare_app(source,destination,runner=self.runner)
            self.assertEqual(installer.bundle_file_hashes(packaged),installer.bundle_file_hashes(existing))

    def test_registry_cannot_override_invalid_signature_or_protocol(self):
        source,packaged,destination,existing=self.desktop_pair()
        self.compatibility(source,existing)
        def signature_failure(args,**kwargs):
            if args[-1]==str(existing.resolve()):return subprocess.CompletedProcess(args,1,b'')
            return self.runner(args,**kwargs)
        installer.prepare_app(source,destination,runner=signature_failure)
        self.assertEqual(installer.bundle_file_hashes(packaged),installer.bundle_file_hashes(existing))
        info=existing/'Contents/Info.plist';value=plistlib.loads(info.read_bytes());value['CFBundleVersion']='999';info.write_bytes(plistlib.dumps(value))
        self.compatibility(source,existing)
        installer.prepare_app(source,destination,runner=self.runner)
        self.assertEqual(installer.bundle_file_hashes(packaged),installer.bundle_file_hashes(existing))

    def test_compatibility_is_bound_to_release_source_and_protocol(self):
        source,_,_,existing=self.desktop_pair()
        for patch_value in ({'sourceSha256':'0'*64},{'protocolVersion':'999'},{'schemaVersion':True}):
            self.compatibility(source,existing,**patch_value)
            self.assertEqual([],installer.trusted_desktop_manifests(source))
        self.compatibility(source,existing)
        self.assertEqual(1,len(installer.trusted_desktop_manifests(source)))
        (source/'desktop_control.swift').write_text('different source release')
        self.assertEqual([],installer.trusted_desktop_manifests(source))

    def test_release_registry_matches_the_checked_in_native_source(self):
        source=Path(__file__).resolve().parent
        self.assertEqual(installer.DESKTOP_SOURCE_SHA256,hashlib.sha256((source/'desktop_control.swift').read_bytes()).hexdigest())
        self.assertTrue(installer.trusted_desktop_manifests(source))

    @unittest.skipUnless(os.name=='posix','POSIX symlink fixture')
    def test_linked_bundle_member_cannot_use_compatibility_manifest(self):
        source,packaged,destination,existing=self.desktop_pair()
        self.compatibility(source,existing)
        outside=self.root/'outside';outside.write_text('untouched')
        (existing/'Contents/extra').symlink_to(outside)
        installer.prepare_app(source,destination,runner=self.runner)
        self.assertEqual('untouched',outside.read_text())
        self.assertEqual(installer.bundle_file_hashes(packaged),installer.bundle_file_hashes(existing))

    def test_signature_failure_preserves_existing_bundle(self):
        packaged = bundle(self.root/"package")
        destination = self.root/"installed"
        existing = bundle(destination)
        executable = existing/"Contents/MacOS"/installer.EXECUTABLE
        executable.write_text("previous version")
        with self.assertRaisesRegex(ValueError, "signature"):
            installer.prepare_app(packaged.parent, destination, packaged, lambda args, **kw: subprocess.CompletedProcess(args, 1))
        self.assertEqual(executable.read_text(), "previous version")

    def test_invalid_identity_is_rejected_before_signing(self):
        app = bundle(self.root)
        with (app/"Contents/Info.plist").open("wb") as file:
            plistlib.dump({"CFBundleIdentifier": "unrelated.app", "CFBundleExecutable": installer.EXECUTABLE}, file)
        with self.assertRaisesRegex(ValueError, "identity"):
            installer.verify_app(app, self.runner)
        self.assertEqual(self.calls, [])

    @unittest.skipUnless(os.name == "posix", "POSIX executable/symlink semantics")
    def test_escaping_executable_symlink_is_rejected(self):
        app = bundle(self.root)
        executable = app/"Contents/MacOS"/installer.EXECUTABLE
        external = self.root/"outside"
        external.write_text("outside")
        external.chmod(0o700)
        executable.unlink()
        executable.symlink_to(external)
        with self.assertRaisesRegex(ValueError, "outside"):
            installer.verify_app(app, self.runner)
        self.assertEqual(self.calls, [])

    @unittest.skipUnless(os.name == "posix", "POSIX executable semantics")
    def test_nonexecutable_bundle_is_rejected(self):
        app = bundle(self.root)
        (app/"Contents/MacOS"/installer.EXECUTABLE).chmod(0o600)
        with self.assertRaisesRegex(ValueError, "executable"):
            installer.verify_app(app, self.runner)

    def test_temporary_python_locations_rejected(self):
        for name in ("/tmp/runtime/python3", "/private/tmp/runtime/python3", "/private/var/folders/a/b/python3", "/Volumes/DAPA/runtime/python3", "/Users/demo/Downloads/DAPA/python3", "/Users/demo/Library/Caches/runtime/python3", "/Users/demo/AppTranslocation/runtime/python3"):
            with self.subTest(path=name), self.assertRaisesRegex(ValueError, "stable"):
                installer.validate_python_location(Path(name))
        installer.validate_python_location(Path("/Users/demo/Library/Application Support/DAPA/runtime/bin/python3"))
        installer.validate_python_location(Path("/usr/bin/python3"))

    def test_app_helper_verifies_entitlement_and_exact_release_script_without_compiler(self):
        source = self.root/"package"
        helper = bundle(source, app_helper=True)
        (source/"apps.js").write_text("fixture apps.js")
        destination = self.root/"installed"
        destination.mkdir()
        installer.prepare_app_helper(source, destination, helper, self.runner)
        self.assertTrue((destination/installer.APP_HELPER_NAME/"Contents/Resources/apps.js").is_file())
        self.assertTrue(all(call[0] == "/usr/bin/codesign" for call in self.calls))
        self.assertEqual(2, sum("--entitlements" in call for call in self.calls))
        (source/"apps.js").write_text("different release")
        with self.assertRaisesRegex(ValueError, "does not match"):
            installer.prepare_app_helper(source, destination, helper, self.runner)

    def test_app_helper_rejects_missing_entitlement(self):
        app = bundle(self.root, app_helper=True)
        with self.assertRaisesRegex(ValueError, "entitlement"):
            installer.verify_app(app, lambda args, **kw: subprocess.CompletedProcess(args, 0, plistlib.dumps({})), app_helper=True)

    def test_app_helper_rejects_automation_only_signature(self):
        app = bundle(self.root, app_helper=True)
        def runner(args, **kwargs):
            return subprocess.CompletedProcess(args, 0, plistlib.dumps({"com.apple.security.automation.apple-events":True}))
        with self.assertRaisesRegex(ValueError, "Calendar entitlement"):
            installer.verify_app(app, runner, app_helper=True)

    def test_old_app_helper_version_is_rejected_before_replacing(self):
        app = bundle(self.root, app_helper=True)
        info = app/'Contents/Info.plist'
        value = plistlib.loads(info.read_bytes()); value['CFBundleVersion'] = '1'
        info.write_bytes(plistlib.dumps(value))
        with self.assertRaisesRegex(ValueError,'version'):
            installer.verify_app(app,self.runner,app_helper=True)
        self.assertEqual([],self.calls)

    def test_no_start_copies_payload_and_uses_stable_locations(self):
        source = self.root/"temporary-package"
        source.mkdir()
        for name in ("bridge.py", "desktop.py", "apps.js", "permissions.py", "tencent_meeting.py"):
            (source/name).write_text("fixture "+name)
        app = bundle(source)
        helper = bundle(source, app_helper=True)
        home = self.root/"home"
        state = home/"Library/Application Support/DAPA/AppBridge"
        runtime = Path("/Users/demo/Library/Application Support/DAPA/runtime/bin/python3")
        args = argparse.Namespace(python_executable=str(runtime), desktop_app=str(app), app_helper=str(helper), allow_writes=True, no_start=True)
        with patch.object(installer, "STATE", state), patch.object(installer, "__file__", str(source/"install.py")), patch.object(installer, "stable_python", return_value=runtime), patch.object(installer.Path, "home", return_value=home):
            agent = installer.install(args, self.runner)
            original_token = (state/"token").read_text()
            installer.install(args, self.runner)
        with agent.open("rb") as file:
            values = plistlib.load(file)
        self.assertEqual(values["ProgramArguments"], [str(runtime), str(state/"bin/bridge.py"), "--state", str(state), "--allow-writes"])
        self.assertEqual(values["WorkingDirectory"], str(state/"bin"))
        self.assertEqual(values["EnvironmentVariables"], {"PYTHONDONTWRITEBYTECODE":"1"})
        self.assertNotIn(str(source), repr(values))
        self.assertEqual((state/"bin/apps.js").read_text(), "fixture apps.js")
        self.assertEqual((state/"bin/permissions.py").read_text(), "fixture permissions.py")
        self.assertEqual((state/"token").read_text(), original_token)
        self.assertTrue(all(call[0] == "/usr/bin/codesign" for call in self.calls))
        if os.name == "posix":
            for path in (agent, state/"token", state/"bin/bridge.py"):
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)


if __name__ == "__main__":
    unittest.main()
