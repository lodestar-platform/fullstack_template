"""Structure of the admission policies in `deploy/policies/`.

Static and offline. The policies' value is the exact identity they trust and the exact deny logic,
so the WHOLE `spec` of each is compared with the expected one: any change to a policy must change
this test deliberately. The readable assertions below the whole-spec ones name the invariants.

Whether a real image is admitted (a signed one, an unsigned one) cannot be decided without a
registry. That is the live test on a kind cluster; `kyverno test` only covers the image-reference
match and, for the alias policy, the full CEL (see deploy/policies/tests/).
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any, cast

import yaml

from tests.supply_chain._changes import outputs_for
from tests.supply_chain._pins import pin
from tests.supply_chain._workflows import REPO, workflow

POLICIES = REPO / "deploy" / "policies"
VERIFY = POLICIES / "kyverno-verify-images.yaml"
ALIASES = POLICIES / "kyverno-deny-image-aliases.yaml"
OWN_SUBJECT_RE = (
    r"^https://github\.com/<Owner>/<Repo>/\.github/workflows/reusable-build\.yml"
    r"@refs/(heads/main|tags/v[^/]+)$"
)
NUMBER = r"(0|[1-9][0-9]*)"
# <shared-ci> and <shared-owner> are filled from .github/shared-ci.txt by the render script.
PLATFORM_SUBJECT_RE = (
    r"^https://github\.com/<shared-ci>/\.github/workflows/reusable-build-sign-attest\.yml"
    rf"@refs/tags/v{NUMBER}\.{NUMBER}\.{NUMBER}$"
)
TYPES = "https://<shared-owner>.github.io/attestations"
# (name in the policy, the kind of the shared CI's statement): what the production profile needs.
STATEMENTS = (
    ("dast", "dast"),
    ("licences", "licences"),
    ("testSummary", "test-summary"),
    ("vulnerabilityScan", "vulnerability-scan"),
)
RULES = [
    {
        "apiGroups": [""],
        "apiVersions": ["v1"],
        "operations": ["CREATE", "UPDATE"],
        "resources": ["pods", "pods/ephemeralcontainers"],
    }
]


def attestor(name: str, identity: str) -> dict[str, Any]:
    return {
        "name": name,
        "cosign": {
            "keyless": {
                "identities": [
                    {
                        "issuer": "https://token.actions.githubusercontent.com",
                        "subjectRegExp": identity,
                    }
                ],
                "additionalExtensions": {"githubWorkflowRepository": "<Owner>/<Repo>"},
            },
            "ctlog": {"url": "https://rekor.sigstore.dev"},
        },
    }


def validations() -> list[dict[str, str]]:
    def attested(images: str, name: str) -> str:
        return (
            f"variables.{images}.all(i, verifyAttestationSignatures(i, attestations.{name},"
            " [attestors.platform]) > 0"
        )

    checks = [
        (
            "variables.platformImages.all(i, verifyImageSignatures(i, [attestors.platform]) > 0)",
            "no signature of the shared build workflow at a final tag",
        ),
        (attested("platformImages", "provenance") + ")", "no provenance statement"),
        (attested("platformImages", "sbom") + ")", "no SBOM statement"),
    ]
    for name, kind in STATEMENTS:
        images = "backendImages" if kind == "dast" else "platformImages"
        checks.append((attested(images, name) + ")", f"no {kind} statement"))
        for field, test, says in (
            ("result", "orValue('') == 'passed'", "does not say passed"),
            ("profile", "orValue('') == 'production'", "is not of the profile production"),
            ("candidate", "orValue(false) == false", "was made with a candidate of the CI"),
        ):
            value = f"extractPayload(i, attestations.{name}).?predicate.?{field}.{test}"
            checks.append((f"{attested(images, name)} && {value})", f"the {kind} statement {says}"))
    return [{"expression": e, "message": f"{m} (wiki/admission-control.md)"} for e, m in checks]


BACKEND = "ghcr.io/<owner>/<repo>/backend"
EXPECTED_VERIFY_SPEC: dict[str, Any] = {
    "validationActions": ["Deny"],
    "failurePolicy": "Fail",
    "webhookConfiguration": {"timeoutSeconds": 30},
    "matchConstraints": {"resourceRules": RULES},
    "matchImageReferences": [{"glob": "ghcr.io/<owner>/<repo>/*"}],
    "validationConfigurations": {"mutateDigest": True, "verifyDigest": True, "required": True},
    "attestors": [attestor("platform", PLATFORM_SUBJECT_RE), attestor("own", OWN_SUBJECT_RE)],
    "attestations": [
        {"name": "provenance", "intoto": {"type": "https://slsa.dev/provenance/v1"}},
        {"name": "sbom", "intoto": {"type": "https://cyclonedx.org/bom"}},
        *({"name": n, "intoto": {"type": f"{TYPES}/{k}/v1"}} for n, k in STATEMENTS),
    ],
    "variables": [
        {
            "name": "allImages",
            "expression": (
                "images.?containers.orValue([]) + images.?initContainers.orValue([])"
                " + images.?ephemeralContainers.orValue([])"
            ),
        },
        {
            "name": "platformImages",
            "expression": (
                "variables.allImages.filter(i, !(verifyImageSignatures(i, [attestors.own]) > 0"
                " && verifyAttestationSignatures(i, attestations.provenance,"
                " [attestors.own]) > 0))"
            ),
        },
        {
            "name": "backendImages",
            "expression": (
                f"variables.platformImages.filter(i, i == '{BACKEND}'"
                f" || i.startsWith('{BACKEND}:') || i.startsWith('{BACKEND}@'))"
            ),
        },
    ],
    "validations": validations(),
}

IMAGE_PATH = "<owner>/<repo>"
ALIAS_PATTERN = rf"^(ghcr\.io|docker\.pkg\.github\.com)\.?(:[0-9]+)?/{IMAGE_PATH}/"
EXPECTED_ALIAS_SPEC: dict[str, Any] = {
    "validationActions": ["Deny"],
    "failurePolicy": "Fail",
    "matchConstraints": {"resourceRules": RULES},
    "variables": [
        {
            "name": "images",
            "expression": (
                "object.spec.containers.map(c, c.image) + "
                "object.spec.?initContainers.orValue([]).map(c, c.image) + "
                "object.spec.?ephemeralContainers.orValue([]).map(c, c.image)"
            ),
        },
        {
            "name": "volumes",
            "expression": (
                "object.spec.?volumes.orValue([])"
                ".filter(v, v.?image.?reference.orValue('') != '').map(v, v.image.reference)"
            ),
        },
        {
            "name": "ours",
            "expression": (
                "(variables.images + variables.volumes)"
                f".filter(i, i.lowerAscii().matches(r'{ALIAS_PATTERN}'))"
            ),
        },
    ],
    "validations": [
        {
            "expression": "!variables.volumes.exists(i, i in variables.ours)",
            "message": (
                f"an image below ghcr.io/{IMAGE_PATH}/ is mounted as a volume, where it is not"
                " verified (wiki/admission-control.md)"
            ),
        },
        {
            "expression": (
                "variables.images.all(i, !(i in variables.ours) || "
                f"i.startsWith('ghcr.io/{IMAGE_PATH}/'))"
            ),
            "message": (
                f"use the lowercase image name ghcr.io/{IMAGE_PATH}/...; a port or another case"
                " would skip verification (wiki/admission-control.md)"
            ),
        },
    ],
}


def load(path: Path) -> dict[str, Any]:
    return cast("dict[str, Any]", yaml.safe_load(path.read_text(encoding="utf-8")))


def spec() -> dict[str, Any]:
    return cast("dict[str, Any]", load(VERIFY)["spec"])


def test_whole_spec_of_the_signature_policy() -> None:
    assert spec() == EXPECTED_VERIFY_SPEC
    # A third attestor would widen the trust.
    assert [a["name"] for a in spec()["attestors"]] == ["platform", "own"]


def test_whole_spec_of_the_alias_policy() -> None:
    assert load(ALIASES)["spec"] == EXPECTED_ALIAS_SPEC


def test_kinds_and_api_versions() -> None:
    assert (load(VERIFY)["apiVersion"], load(VERIFY)["kind"]) == (
        "policies.kyverno.io/v1",
        "ImageValidatingPolicy",
    )
    assert (load(ALIASES)["apiVersion"], load(ALIASES)["kind"]) == (
        "policies.kyverno.io/v1",
        "ValidatingPolicy",
    )


def test_both_policies_deny_and_fail_closed() -> None:
    for p in (VERIFY, ALIASES):
        assert load(p)["spec"]["validationActions"] == ["Deny"]
        assert load(p)["spec"]["failurePolicy"] == "Fail"


def test_ephemeral_containers_are_evaluated() -> None:
    for p in (VERIFY, ALIASES):
        res = load(p)["spec"]["matchConstraints"]["resourceRules"][0]["resources"]
        assert "pods/ephemeralcontainers" in res


def test_identity_is_the_shared_workflow_that_signs() -> None:
    # The SAN names the workflow that signs, so the regexp must name the file release.yml calls.
    called = workflow("release.yml")["jobs"]["images"]["uses"].split("@")[0].rsplit("/", 1)[1]
    assert called.replace(".", r"\.") in PLATFORM_SUBJECT_RE


def test_placeholders_use_the_two_spellings() -> None:
    text = VERIFY.read_text(encoding="utf-8") + ALIASES.read_text(encoding="utf-8")
    assert not re.search(r"your[-_]service[-_]name", text, re.IGNORECASE)
    assert "<owner>/<repo>" in text
    assert "<Owner>/<Repo>" in text


def test_policy_changes_trigger_the_tests_on_pull_requests(tmp_path: Path) -> None:
    # The structure tests run in the backend job; its path filter must see these files.
    answers = outputs_for(tmp_path, ["deploy/policies/x.yaml", "wiki/x.md"])
    for path, answer in answers.items():
        assert answer["backend"] == "true", path


KIND_VARIANT = POLICIES / "test" / "kyverno-verify-images-kind.yaml"
KIND_VALUES = POLICIES / "test" / "kyverno-values.yaml"


def test_the_kind_variant_differs_from_the_policy_only_where_kind_must() -> None:
    """tests/k8s/test_admission.py proves the variant on kind; this keeps it the same policy."""
    variant, production = load(KIND_VARIANT), load(VERIFY)
    assert variant["metadata"].pop("name") == "verify-signed-images-kind"
    assert production["metadata"].pop("name") == "verify-signed-images"
    vspec, pspec = variant["spec"], production["spec"]
    # The scope: the test's namespace only, and the test registry's images.
    selector = vspec["matchConstraints"].pop("namespaceSelector")
    assert selector == {"matchLabels": {"kubernetes.io/metadata.name": "fst-admission"}}
    assert vspec.pop("matchImageReferences") == [{"glob": "fst-registry:5000/fst/*"}]
    pspec.pop("matchImageReferences")
    # The attestors: the ephemeral key the test writes in, and no transparency log. It stands for
    # both, so the kind test proves the policy for the repository's own signer and the refusals of
    # an image that is unsigned, signed by another key, or without provenance. That an image of the
    # shared build passes with its statements is proven in the shared CI's repository.
    key = {
        "key": {"data": "<public-key>"},
        "ctlog": {"insecureIgnoreTlog": True, "insecureIgnoreSCT": True},
    }
    assert vspec.pop("attestors") == [
        {"name": "platform", "cosign": key},
        {"name": "own", "cosign": key},
    ]
    pspec.pop("attestors")
    # The backend of the test registry, in place of the repository's.
    backend = "ghcr.io/<owner>/<repo>/backend"
    for variable in pspec["variables"]:
        variable["expression"] = variable["expression"].replace(
            backend, "fst-registry:5000/fst/backend"
        )
    # Everything else, every validation included, is the policy's own.
    assert variant == production


def kind_images_problems(path: Path) -> list[str]:
    """What is wrong with the images of a Kyverno values file (ghcr.io, by digest)."""
    text = path.read_text(encoding="utf-8")
    admission = load(path)["admissionController"]
    problems = []
    for name, key in (("kyvernopre", "initContainer"), ("kyverno", "container")):
        image = admission[key]["image"]
        if image.get("registry") != "ghcr.io":
            problems.append(f"{name}: registry {image.get('registry')!r}")
        if not re.fullmatch(r"v\d+\.\d+\.\d+@sha256:[0-9a-f]{64}", image["tag"]):
            problems.append(f"{name}: tag {image['tag']!r}")
        if f"# renovate: image=ghcr.io/kyverno/{name}\n" not in text:
            problems.append(f"{name}: renovate comment")
    return problems


def test_the_kind_kyverno_images_come_from_ghcr_io_by_digest() -> None:
    """reg.kyverno.io is only a front for ghcr.io and fails alone; the origin is the one to pull."""
    assert kind_images_problems(KIND_VALUES) == []


def test_the_kind_kyverno_is_the_pinned_release_by_digest_with_admission_only() -> None:
    cli, chart = pin("kyverno"), pin("kyverno-chart")
    assert chart.startswith("3.")  # the chart's own line (3.10.x is Kyverno 1.20.x)
    values = load(KIND_VALUES)
    admission = values["admissionController"]
    for image in (admission["initContainer"]["image"], admission["container"]["image"]):
        assert re.fullmatch(rf"v{re.escape(cli)}@sha256:[0-9a-f]{{64}}", image["tag"]), image
    for controller in ("backgroundController", "cleanupController", "reportsController"):
        assert values[controller] == {"enabled": False}, controller
    # The registry's TLS is trusted through the CA the test passes, never by turning checks off.
    assert "allowInsecure" not in KIND_VALUES.read_text(encoding="utf-8")
    assert "allowInsecureRegistry" not in KIND_VARIANT.read_text(encoding="utf-8")
