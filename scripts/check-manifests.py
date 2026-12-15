"""Строгая проверка манифестов и правил после helm template."""

import argparse
import hashlib
import json
from os.path import relpath
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from urllib.request import urlopen

import yaml


KUBERNETES = "1.34.0"
ARGO = "https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.6/manifests/crds"
PLATFORM = Path("tmp/platform-rendered")
CACHE = PLATFORM / "cache"

# В схеме Prometheus Operator знак равенства встречается без кавычек.
Loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
Loader.add_constructor("tag:yaml.org,2002:value", Loader.construct_scalar)


def fetch(url, digest):
    file = CACHE / url.rsplit("/", 1)[1]
    if not file.exists() or hashlib.sha256(file.read_bytes()).hexdigest() != digest:
        with urlopen(url, timeout=60) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"SHA-256 mismatch: {url}")
        file.write_bytes(data)
    return file


def strict(schema):
    if not isinstance(schema, dict):
        return
    if schema.get("type") == "object" and not schema.get("x-kubernetes-preserve-unknown-fields"):
        schema.setdefault("additionalProperties", False)
    for field in schema.get("properties", {}).values():
        strict(field)
    strict(schema.get("items"))
    strict(schema.get("additionalProperties"))


def documents(file):
    with file.open(encoding="utf-8-sig") as stream:
        yield from filter(None, yaml.load_all(stream, Loader=Loader))


def write_schemas(directory):
    # В стандартном наборе kubeconform нет схемы самих определений CRD.
    source = fetch(
        f"https://raw.githubusercontent.com/kubernetes/kubernetes/v{KUBERNETES}/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json",
        "e67d9d38b1cd5d7e74181275586105f58c5ac0d364f619dfe1dd2d63f11a2eb4",
    )
    components = json.loads(source.read_bytes())["components"]
    for schema in components["schemas"].values():
        strict(schema)
    definition = components["schemas"]["io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1.CustomResourceDefinition"]

    def write(group, kind, version, schema):
        props = schema["properties"]
        props["apiVersion"] = {"enum": [f"{group}/{version}"]}
        props["kind"] = {"enum": [kind]}
        props["metadata"] = definition["properties"]["metadata"]
        strict(schema)
        path = directory / group / f"{kind.lower()}_{version}.json"
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps({**schema, "components": components}), encoding="utf-8")

    write("apiextensions.k8s.io", "CustomResourceDefinition", "v1", definition)
    sources = [
        PLATFORM / "base-prod.yaml",
        PLATFORM / "kube-prometheus-stack-prod.yaml",
        fetch(f"{ARGO}/application-crd.yaml", "9fd0da3e7097ad6d1af614fabd5c960bc7ddb00d768c3ef485a2fda6e9460df8"),
        fetch(f"{ARGO}/applicationset-crd.yaml", "980128848a8d2152b946aec6a11cdd1174b38b04587f4fba94537c040fd84202"),
        fetch(f"{ARGO}/appproject-crd.yaml", "084150a2feccd188a1dee09cd8a3a259dfacecdfb7e10037df78900f60816482"),
    ]
    for file in sources:
        for resource in documents(file):
            if resource["kind"] != "CustomResourceDefinition":
                continue
            spec = resource["spec"]
            for version in spec["versions"]:
                if version["served"]:
                    write(spec["group"], spec["names"]["kind"], version["name"], version["schema"]["openAPIV3Schema"])


def check(directory, schemas):
    write_schemas(directory)
    standard = Path(relpath(schemas)).as_posix() + "/{{.ResourceKind}}.json" if schemas else "default"
    custom = directory.as_posix() + "/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
    command = ["kubeconform", "-strict", "-summary", "-kubernetes-version", KUBERNETES,
               "-schema-location", custom, "-schema-location", standard, "-cache", CACHE]
    for folder in (Path("tmp/exchange-rendered"), PLATFORM, Path("deploy/argocd"), Path("monitoring")):
        files = sorted(folder.glob("*.yaml" if folder.parts[0] == "tmp" else "**/*.yaml"))
        if not files:
            raise FileNotFoundError(folder)
        print(folder, flush=True)
        subprocess.run([*command, *files], check=True)

    rules = []
    for path in Path("monitoring/rules").rglob("*.yaml"):
        for doc in documents(path):
            if doc["kind"] == "PrometheusRule":
                file = directory / f"rules-{len(rules)}.yaml"
                file.write_text(yaml.safe_dump(doc["spec"], allow_unicode=True), encoding="utf-8")
                rules.append(file)
    if not rules:
        raise ValueError("No PrometheusRule resources")
    subprocess.run(["promtool", "check", "rules", *rules], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--schemas", type=Path)
    with TemporaryDirectory(dir="tmp") as work:
        check(Path(relpath(work)), parser.parse_args().schemas)
