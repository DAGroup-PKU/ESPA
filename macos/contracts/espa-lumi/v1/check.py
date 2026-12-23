# SPDX-License-Identifier: MIT
"""Offline consistency tests for contract fixtures. No live manager or download."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import unittest

from jsonschema import Draft202012Validator, ValidationError


ROOT = Path(__file__).resolve().parent
SCHEMA = json.loads((ROOT / "schema.json").read_bytes())
CATALOG = (ROOT / "catalog.example.json").read_bytes()
EXCHANGES = json.loads((ROOT / "exchanges.example.json").read_bytes())


def validate(name, value):
    Draft202012Validator({**SCHEMA, "$ref": "#/$defs/" + name}).validate(value)


def index(items, key):
    result = {key(item): item for item in items}
    if len(result) != len(items):
        raise ValueError("duplicate identity")
    return result


def identity(item):
    return item["id"], item["version"]


def installed(item):
    return {k: item[k] for k in ("id", "version", "sha256")}


class ProtocolFixtures(unittest.TestCase):
    def setUp(self):
        self.catalog = json.loads(CATALOG)
        self.messages = deepcopy(EXCHANGES)

    def test_schema(self):
        Draft202012Validator.check_schema(SCHEMA)

    def check_catalog(self):
        c = self.catalog
        validate("catalog", c)
        self.assertIs(c["testOnly"], True)
        components = index(c["components"], identity)
        weights = index(c["weights"], lambda w: w["weightsId"])
        combinations = index(c["combinations"], lambda k: k["combinationId"])
        for key, item in components.items():
            raw = (ROOT / (item["id"] + ".example.json")).read_bytes()
            self.assertEqual(sha256(raw).hexdigest(), item["manifestSha256"])
            manifest = json.loads(raw)
            validate("componentManifest", manifest)
            self.assertEqual(identity(manifest), key)
            files = index(manifest["files"], lambda f: f["path"].casefold())
            self.assertNotIn("component.json", files)
            self.assertEqual(sum(f["bytes"] for f in files.values()), item["expandedBytes"])
            if item["id"] == "lumi-core":
                self.assertTrue(files["bin/lumi-manager"]["executable"])
        for combo in combinations.values():
            refs = index(combo["components"], lambda r: r["id"])
            self.assertIn("lumi-core", refs)
            def visit(key, ancestors):
                self.assertNotIn(key, ancestors)
                self.assertEqual(identity(refs[key[0]]), key)
                for dep in components[key]["requires"]:
                    visit(identity(dep), ancestors | {key})

            for ref in refs.values():
                visit(identity(ref), set())
            weight = weights[combo["weightsId"]]
            paths = index(weight["files"], lambda f: f["path"].casefold())
            if combo["runnerId"] == "qwen36-affine":
                self.assertEqual(weight["format"], "SafeTensors")
                self.assertEqual(sum(p.endswith(".safetensors") for p in paths), 4)
                self.assertTrue({"config.json", "tokenizer.json", "model.safetensors.index.json"} <= paths.keys())
            else:
                self.assertEqual(combo["runnerId"], "qwen38-gsqrco")
                self.assertEqual(weight["format"], "GGUF")
                self.assertEqual(set(paths), {"q2_0/mock-main.gguf", "q2_0/mock-ple.gguf"})

    def test_catalog_and_manifests(self):
        self.check_catalog()

    def test_missing_shard_or_dependency(self):
        for change in ("missingShard", "missingPLE", "conflictingVersion", "cycle"):
            self.catalog = json.loads(CATALOG)
            if change == "missingShard":
                self.catalog["weights"][0]["files"].pop()
            elif change == "missingPLE":
                self.catalog["weights"][1]["files"].pop()
            elif change == "conflictingVersion":
                self.catalog["components"][1]["requires"][0]["version"] = "2.0.0"
            else:
                self.catalog["components"][0]["requires"] = [{"id": "lumi-core", "version": "1.0.0"}]
            with self.subTest(change=change), self.assertRaises(AssertionError):
                self.check_catalog()

    def test_unavailable_capability(self):
        for value in (None, True, 0, 2, "1"):
            caps = dict(self.messages["capabilities"], packageAPI=value)
            if value is None:
                del caps["packageAPI"]
            with self.subTest(value=value), self.assertRaises(ValidationError):
                validate("capabilities", caps)

    def test_context_control_is_optional_and_describes_the_active_runner(self):
        model = dict(self.messages["probes"][0]["model"])
        model.pop("context_control", None)
        model.pop("runner_context_limit", None)
        validate("boundModel", model)
        validate("boundModel", dict(model, runner_context_limit=2097152))
        for value in (False, 0, -1, 1.5, "8192"):
            with self.subTest(value=value), self.assertRaises(ValidationError):
                validate("boundModel", dict(model, runner_context_limit=value))
        for value in ("request", "launch"):
            validate("boundModel", dict(model, context_control=value))
        for value in (False, None, 8192, "unlimited"):
            with self.subTest(value=value), self.assertRaises(ValidationError):
                validate("boundModel", dict(model, context_control=value))

    def check_exchanges(self):
        gen, caps = self.messages["generation"], self.messages["capabilities"]
        active = self.messages["active"]
        validate("active", active)
        self.assertEqual(active["current"], gen["generationId"])
        self.assertNotEqual(active["current"], active["previous"])
        validate("generation", gen)
        validate("capabilities", caps)
        self.assertEqual(gen["generationId"], caps["generationId"])
        inventory = index(caps["components"], identity)
        self.assertEqual(gen["core"]["id"], "lumi-core")
        self.assertEqual(inventory[identity(gen["core"])], gen["core"])
        components = index(self.catalog["components"], identity)
        weights = index(self.catalog["weights"], lambda w: w["weightsId"])
        combos = index(self.catalog["combinations"], lambda c: c["combinationId"])
        bindings = index(gen["bindings"], lambda b: b["modelId"])
        self.assertEqual(set(bindings), {p["request"]["modelId"] for p in self.messages["probes"]})
        self.assertEqual({b["combinationId"] for b in bindings.values()}, set(combos))
        for probe in self.messages["probes"]:
            req, res, row = probe["request"], probe["body"], probe["model"]
            self.assertEqual(probe["status"], 200)
            validate("probeRequest", req)
            validate("probeSuccess", res)
            validate("boundModel", row)
            self.assertEqual(bindings[req["modelId"]], req)
            self.assertEqual(req["catalogSha256"], sha256(CATALOG).hexdigest())
            self.assertEqual(req["catalogRevision"], self.catalog["revision"])
            self.assertEqual({k: res[k] for k in req}, req)
            self.assertEqual(res["generationId"], gen["generationId"])
            combo = combos[req["combinationId"]]
            for field in ("runnerId", "weightsId"):
                self.assertEqual(res[field], combo[field])
            expected = {identity(r): installed(components[identity(r)]) for r in combo["components"]}
            self.assertEqual(index(res["components"], identity), expected)
            self.assertEqual(expected[identity(gen["core"])], gen["core"])
            for key, value in expected.items():
                self.assertEqual(inventory[key], value)
            self.assertEqual(row["id"], req["modelId"])
            self.assertEqual(row["weight_format"], weights[res["weightsId"]]["format"])
            for field in ("combinationId", "generationId", "runnerId"):
                self.assertEqual(row[field], res[field])

    def test_both_models(self):
        self.check_exchanges()

    def test_conflicts(self):
        cases = self.messages["conflicts"]
        self.assertEqual({c["body"]["code"] for c in cases},
                         set(SCHEMA["$defs"]["probeConflict"]["properties"]["code"]["enum"]))
        for case in cases:
            self.assertEqual(case["status"], 409)
            validate("probeConflict", case["body"])

    def test_invalid_requests(self):
        request = self.messages["probes"][0]["request"]
        for change in ({"modelId": "lumi-managed:dapa/abc"}, {"path": "/tmp/any"},
                       {"url": "https://example.invalid/"}, {"command": "run"},
                       {"catalogRevision": True}, {"catalogSha256": "abc"}):
            with self.subTest(change=change), self.assertRaises(ValidationError):
                validate("probeRequest", {**request, **change})

    def test_invalid_paths(self):
        for path in ("../secret", "/absolute", "sub/../outside", "sub//file", "C:\\file"):
            with self.subTest(path=path), self.assertRaises(ValidationError):
                validate("relativePath", path)

    def test_reject_mismatched_exchanges(self):
        for field, other in (("runnerId", "qwen38-gsqrco"), ("weightsId", "other"),
                             ("modelId", "dapa/wrong"), ("catalogRevision", 8),
                             ("generationId", "00000000-0000-4000-8000-000000000008"),
                             ("catalogSha256", "a" * 64)):
            self.messages = deepcopy(EXCHANGES)
            self.messages["probes"][0]["body"][field] = other
            with self.subTest(field=field), self.assertRaises(AssertionError):
                self.check_exchanges()

    def test_reject_missing_component_and_stale_model(self):
        for change in ("missing", "differentDigest", "stale", "otherVersion"):
            self.messages = deepcopy(EXCHANGES)
            probe = self.messages["probes"][0]
            if change == "missing":
                self.messages["capabilities"]["components"].pop()
            elif change == "differentDigest":
                probe["body"]["components"][1]["sha256"] = "b" * 64
            elif change == "otherVersion":
                probe["body"]["components"][1]["version"] = "2.0.0"
            else:
                probe["model"]["availability"] = "stale"
            with self.subTest(change=change), self.assertRaises((AssertionError, KeyError, ValidationError)):
                self.check_exchanges()


if __name__ == "__main__":
    unittest.main()
